package engine

import (
	"context"
	"encoding/json"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/miekg/dns"
	M "github.com/sagernet/sing/common/metadata"
)

func TestAndroidTrafficSamplesSeparateActualRoutes(t *testing.T) {
	var traffic androidTraffic
	direct := traffic.start("tapo", androidRouteDecision{"direct", "local"})
	gateway := traffic.start("tapo", androidRouteDecision{"gateway", "app"})
	failed := traffic.start("", androidRouteDecision{"other-gateway", "default"})
	traffic.dialed(direct, true, false)
	traffic.dialed(gateway, true, false)
	traffic.dialed(failed, false, true)
	traffic.blocked("tapo", androidRouteDecision{"reject", "ip"})
	direct.down.Add(1000)
	gateway.up.Add(500)
	traffic.sample(time.Now(), time.Second)
	payload, err := json.Marshal(traffic.snapshot())
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		`"app":"tapo","route":"direct","reason":"local","down_bps":8000,"up_bps":0,"status":"active"`,
		`"app":"tapo","route":"gateway","reason":"app","down_bps":0,"up_bps":4000,"status":"active"`,
		`"app":"","route":"other-gateway","reason":"default","down_bps":0,"up_bps":0,"status":"failed"`,
		`"app":"tapo","route":"reject","reason":"ip","down_bps":0,"up_bps":0,"status":"blocked"`,
	} {
		if !strings.Contains(string(payload), want) {
			t.Fatalf("missing %s in %s", want, payload)
		}
	}
	traffic.end(direct, false)
	traffic.sample(time.Now().Add(6*time.Second), time.Second)
	samples := traffic.snapshot()
	if len(samples) != 1 || samples[0].Route != "gateway" || samples[0].UpBPS != 0 {
		t.Fatalf("expected one currently idle active gateway after expiry, got %+v", samples)
	}
}

func TestAndroidMeasuredUDPDoesNotChangeDNSFraming(t *testing.T) {
	socket, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := &dns.Server{PacketConn: socket, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, query *dns.Msg) {
		_ = w.WriteMsg(new(dns.Msg).SetReply(query))
	})}
	go server.ActivateAndServe()
	t.Cleanup(func() { _ = server.Shutdown(); _ = socket.Close() })

	counter := new(androidTrafficCounter)
	resolver := &tunnelDNS{
		connect: func(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
			if network != "udp" {
				t.Errorf("DNS should succeed over UDP, got fallback %s", network)
			}
			conn, err := (&net.Dialer{}).DialContext(ctx, network, destination.String())
			if err != nil {
				return nil, err
			}
			return measureAndroidDNSConn(conn, counter, func() {}, nil), nil
		},
	}
	address := socket.LocalAddr().(*net.UDPAddr).AddrPort()
	response, err := resolver.exchangeTransport(context.Background(), new(dns.Msg).SetQuestion("example.test.", dns.TypeA),
		"udp", M.SocksaddrFromNetIP(netip.AddrPortFrom(address.Addr().Unmap(), address.Port())))
	if err != nil || response.Rcode != dns.RcodeSuccess || counter.down.Load() == 0 || counter.up.Load() == 0 {
		t.Fatalf("response=%v err=%v down=%d up=%d", response, err, counter.down.Load(), counter.up.Load())
	}
}

func TestAndroidTrafficShowsTheBusiestIdentifiedAppAcrossRoutes(t *testing.T) {
	var traffic androidTraffic
	direct := traffic.start("tapo", androidRouteDecision{"direct", "local"})
	gateway := traffic.start("tapo", androidRouteDecision{"gateway", "app"})
	other := traffic.start("browser", androidRouteDecision{"gateway", "app"})
	unknown := traffic.start("", androidRouteDecision{"direct", "default"})
	for _, entry := range []*androidTrafficCounter{direct, gateway, other, unknown} {
		traffic.dialed(entry, true, false)
	}

	now := time.Now()
	direct.down.Add(300)
	gateway.up.Add(150)
	unknown.down.Add(9000)
	traffic.sample(now, time.Second)
	other.down.Add(320)
	traffic.sample(now.Add(time.Second), time.Second)
	traffic.sample(now.Add(2*time.Second), time.Second)

	want := AndroidTopTraffic{App: "tapo", DownBPS: 800, UpBPS: 400}
	if got := traffic.topApp(); got != want {
		t.Fatalf("top app = %+v, want %+v", got, want)
	}
	traffic.sample(now.Add(3*time.Second), time.Second)
	if got := traffic.topApp(); got.App != "browser" {
		t.Fatalf("top app after traffic ages out = %+v", got)
	}
	traffic.sample(now.Add(4*time.Second), time.Second)
	if got := traffic.topApp(); got != (AndroidTopTraffic{}) {
		t.Fatalf("top app in an idle window = %+v", got)
	}
}
