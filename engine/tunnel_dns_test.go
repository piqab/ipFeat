package engine

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/miekg/dns"
	M "github.com/sagernet/sing/common/metadata"
)

func TestSystemDNSOverUDPAndTCP(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 7*time.Second)
	defer cancel()
	tcp, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer tcp.Close()
	udp, err := net.ListenPacket("udp4", tcp.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer udp.Close()
	handler := dns.HandlerFunc(func(writer dns.ResponseWriter, query *dns.Msg) {
		reply := new(dns.Msg).SetReply(query)
		reply.Answer = []dns.RR{&dns.A{
			Hdr: dns.RR_Header{Name: query.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 60},
			A:   net.IPv4(192, 0, 2, 42),
		}}
		_ = writer.WriteMsg(reply)
	})
	for _, server := range []*dns.Server{{Listener: tcp, Handler: handler}, {PacketConn: udp, Handler: handler}} {
		started := make(chan struct{})
		server.NotifyStartedFunc = func() { close(started) }
		go server.ActivateAndServe()
		select {
		case <-started:
		case <-ctx.Done():
			t.Fatal("DNS server startup timed out")
		}
		defer server.Shutdown()
	}
	address := M.ParseSocksaddr(tcp.Addr().String())
	policy, err := OpenPolicy(ctx, ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer policy.Close()
	proxy, err := NewProxy(ctx, policy, Profile{Version: 1, Name: "test", Default: "direct", BlockIPv6: true})
	if err != nil {
		t.Fatal(err)
	}
	resolver := &tunnelDNS{server: address, names: make(map[netip.Addr]dnsName)}
	resolver.connect = func(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
		return proxy.dialNetwork(ctx, &net.Dialer{}, network, "direct", destination)
	}
	query := new(dns.Msg).SetQuestion("host.example.", dns.TypeA)
	wire, err := query.Pack()
	if err != nil {
		t.Fatal(err)
	}
	if result := resolver.replyPacket(ctx, wire, address); new(dns.Msg).Unpack(result) != nil {
		t.Fatal("no valid DNS UDP response")
	}
	client, server := net.Pipe()
	client.SetDeadline(time.Now().Add(4 * time.Second))
	defer client.Close()
	defer server.Close()
	go resolver.serveTCP(ctx, server, address)
	answer, _, err := (&dns.Client{Timeout: 2 * time.Second}).ExchangeWithConnContext(ctx, query, &dns.Conn{Conn: client})
	if err != nil || len(answer.Answer) != 1 {
		t.Fatalf("DNS TCP exchange failed: %v", err)
	}
	ip := netip.MustParseAddr("192.0.2.42")
	if got := resolver.name(ip); got != "host.example" {
		t.Fatalf("DNS mapping not available: %q", got)
	}
	other := new(dns.Msg).SetQuestion("another.example.", dns.TypeA)
	_ = resolver.exchange(ctx, other, "udp", address)
	if got := resolver.name(ip); got != "" {
		t.Fatalf("shared IP was incorrectly assigned to %q", got)
	}
}

func TestSystemDNSRetriesTCPWhenUDPIsSilent(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	resolver := &tunnelDNS{server: M.ParseSocksaddr("192.0.2.53:53")}
	var attempts []string
	resolver.connect = func(_ context.Context, transport string, server M.Socksaddr) (net.Conn, error) {
		if server != resolver.server {
			t.Fatalf("DNS retry changed resolver to %s", server)
		}
		attempts = append(attempts, transport)
		if transport == "udp" {
			return nil, os.ErrDeadlineExceeded
		}
		client, peer := net.Pipe()
		go func() {
			defer peer.Close()
			serverConn := &dns.Conn{Conn: peer}
			query, err := serverConn.ReadMsg()
			if err == nil {
				_ = serverConn.WriteMsg(new(dns.Msg).SetRcode(query, dns.RcodeNameError))
			}
		}()
		return client, nil
	}
	if err := resolver.checkResolver(ctx); err != nil {
		t.Fatalf("the startup check should accept DNS over TCP: %v", err)
	}
	if !slices.Equal(attempts, []string{"udp", "tcp"}) {
		t.Fatalf("unexpected transports: %v", attempts)
	}
	query := new(dns.Msg).SetQuestion("invalid.", dns.TypeA)
	if answer := resolver.exchange(ctx, query, "udp", resolver.server); answer.Rcode != dns.RcodeNameError {
		t.Fatalf("ordinary DNS query should also retry TCP, got %s", dns.RcodeToString[answer.Rcode])
	}
}

func TestSystemShadowsocksUDP(t *testing.T) {
	binary := os.Getenv("IPFEAT_PATCHED_SING_BOX")
	if binary == "" {
		t.Skip("set IPFEAT_PATCHED_SING_BOX for the Shadowsocks interoperability test")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	echo, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		var buffer [32]byte
		size, peer, err := echo.ReadFrom(buffer[:])
		if err == nil {
			_, _ = echo.WriteTo(buffer[:size], peer)
		}
	}()
	reservation, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := uint16(reservation.Addr().(*net.TCPAddr).Port)
	reservation.Close()
	outbound := Outbound{Tag: "ss", Type: "shadowsocks", Server: "127.0.0.1", Port: port,
		Method: "2022-blake3-aes-128-gcm", Password: "AAAAAAAAAAAAAAAAAAAAAA=="}
	config, err := json.Marshal(map[string]any{
		"log": map[string]string{"level": "error"},
		"inbounds": []map[string]any{{
			"type": "shadowsocks", "listen": outbound.Server, "listen_port": port,
			"method": outbound.Method, "password": outbound.Password,
		}},
		"outbounds": []map[string]string{{"type": "direct", "tag": "direct"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "server.json")
	if err := os.WriteFile(path, config, 0600); err != nil {
		t.Fatal(err)
	}
	server := exec.CommandContext(ctx, binary, "run", "-c", path)
	server.Stderr = os.Stderr
	if err := server.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = server.Process.Signal(os.Interrupt)
		_ = server.Wait()
	}()
	dialer := &net.Dialer{Timeout: 250 * time.Millisecond}
	for {
		probe, err := dialer.DialContext(ctx, "tcp4", outbound.address())
		if err == nil {
			probe.Close()
			break
		}
		if ctx.Err() != nil {
			t.Fatal("Shadowsocks listener did not start")
		}
		time.Sleep(25 * time.Millisecond)
	}
	policy, err := OpenPolicy(ctx, ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer policy.Close()
	proxy, err := NewProxy(ctx, policy, Profile{Version: 1, Name: "test", Default: "ss", Outbound: []Outbound{outbound}})
	if err != nil {
		t.Fatal(err)
	}
	conn, err := proxy.dialNetwork(ctx, dialer, "udp", "ss", M.SocksaddrFromNet(echo.LocalAddr()))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	payload := []byte("UDP through Shadowsocks")
	if _, err := conn.Write(payload); err != nil {
		t.Fatal(err)
	}
	answer := make([]byte, len(payload))
	if _, err := io.ReadFull(conn, answer); err != nil || string(answer) != string(payload) {
		t.Fatalf("UDP relay failed: %q %v", answer, err)
	}
}
