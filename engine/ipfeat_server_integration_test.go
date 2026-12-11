//go:build darwin && !ios && with_quic

package engine

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"syscall"
	"testing"
	"time"

	"github.com/piqab/ipFeat/engine/server"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/protocol/anytls"
	"github.com/sagernet/sing-box/protocol/hysteria2"
	"github.com/sagernet/sing-box/protocol/shadowsocks"
	"github.com/sagernet/sing-box/protocol/trojan"
	"github.com/sagernet/sing-box/protocol/vless"
	"github.com/sagernet/sing-box/protocol/vmess"
	"github.com/sagernet/sing/common/control"
	singjson "github.com/sagernet/sing/common/json"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/pause"
)

func TestIPFeatServerRoundTripsAndConcurrentInstances(t *testing.T) {
	const host = "192.0.2.1"
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	echo, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		for {
			conn, err := echo.Accept()
			if err != nil {
				return
			}
			go func() { defer conn.Close(); _, _ = io.Copy(conn, conn) }()
		}
	}()
	destination := M.SocksaddrFromNetIP(echo.Addr().(*net.TCPAddr).AddrPort())

	udpEcho, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer udpEcho.Close()
	go func() {
		payload := make([]byte, 4096)
		for {
			n, peer, err := udpEcho.ReadFromUDP(payload)
			if err != nil {
				return
			}
			_, _ = udpEcho.WriteToUDP(payload[:n], peer)
		}
	}()
	udpDestination := M.SocksaddrFromNetIP(udpEcho.LocalAddr().(*net.UDPAddr).AddrPort())

	for _, protocol := range []string{"shadowsocks", "vless", "vmess", "trojan", "hysteria2", "anytls"} {
		t.Run(protocol, func(t *testing.T) {
			first := startServerTestInstance(t, ctx, protocol, host)
			defer first.close()
			first.roundTrip(t, ctx, "tcp", destination)
			first.roundTrip(t, ctx, "udp", udpDestination)
			if protocol == "vless" {
				second := startServerTestInstance(t, ctx, protocol, host)
				defer second.close()
				if first.tag == second.tag {
					t.Fatal("duplicate VLESS route")
				}
				second.roundTrip(t, ctx, "tcp", destination)
				first.roundTrip(t, ctx, "tcp", destination)
				first.roundTrip(t, ctx, "udp", udpDestination)
			}
		})
	}
}

type serverTestInstance struct {
	tag     string
	clients systemTransports
	close   func()
}

func startServerTestInstance(t *testing.T, ctx context.Context, protocol, host string) serverTestInstance {
	t.Helper()
	tcp, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := tcp.Addr().(*net.TCPAddr).Port
	tcp.Close()
	profile, err := server.NewProfile(protocol, host, port)
	if err != nil {
		t.Fatal(err)
	}
	instance, err := server.Open(ctx, profile.Config, false)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = instance.Close() })
	// The production client avoids loopback gateways. Use the same protocol clients
	// with a loopback socket here so existing OS routing cannot affect the test.
	var document map[string]any
	if err := json.Unmarshal(profile.Outbound, &document); err != nil {
		t.Fatal(err)
	}
	document["server"] = "127.0.0.1"
	data, err := json.Marshal(document)
	if err != nil {
		t.Fatal(err)
	}
	registry := outbound.NewRegistry()
	shadowsocks.RegisterOutbound(registry)
	vless.RegisterOutbound(registry)
	vmess.RegisterOutbound(registry)
	trojan.RegisterOutbound(registry)
	hysteria2.RegisterOutbound(registry)
	anytls.RegisterOutbound(registry)
	network := &protocolNetwork{finder: control.NewDefaultInterfaceFinder(), bind: func(string, string, syscall.RawConn) error { return nil }}
	clientCtx := pause.WithDefaultManager(service.ContextWithDefaultRegistry(ctx))
	clientCtx = service.ContextWith[option.OutboundOptionsRegistry](clientCtx, registry)
	clientCtx = service.ContextWith[adapter.NetworkManager](clientCtx, network)
	logger := log.NewNOPFactory().Logger()
	scope := adapter.NewScope(clientCtx, logger)
	t.Cleanup(func() { _ = scope.Close() })
	var options option.Outbound
	if err := singjson.UnmarshalContext(scope.Context(), data, &options); err != nil {
		t.Fatal(err)
	}
	client, err := registry.CreateOutbound(scope.Context(), nil, logger, options.Tag, options.Type, options.Options)
	if err != nil {
		t.Fatal(err)
	}
	clients := &protocolClients{available: map[string]adapter.Outbound{options.Tag: client},
		order: []string{options.Tag}, scope: scope, network: network}
	if err := clients.start(network.finder, network.bind); err != nil {
		t.Fatal(err)
	}
	return serverTestInstance{"ipfeat-" + profile.ID, clients, clients.close}
}

func (instance serverTestInstance) roundTrip(t *testing.T, ctx context.Context, network string, destination M.Socksaddr) {
	t.Helper()
	ctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	conn, err := instance.clients.dial(ctx, network, instance.tag, destination)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	if _, err := io.WriteString(conn, "ipfeat"); err != nil {
		t.Fatal(err)
	}
	var reply [6]byte
	if _, err := io.ReadFull(conn, reply[:]); err != nil || string(reply[:]) != "ipfeat" {
		t.Fatalf("reply = %q, error = %v", reply, err)
	}
}
