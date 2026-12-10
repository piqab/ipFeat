//go:build (darwin && !ios) || android

package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"syscall"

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
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/bufio"
	"github.com/sagernet/sing/common/control"
	singjson "github.com/sagernet/sing/common/json"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/pause"
)

// These are outbound protocol clients only. ipFeat owns route selection,
// DNS, system interception and the service lifecycle.
type protocolClients struct {
	available map[string]adapter.Outbound
	rejected  map[string]error
	order     []string
	scope     *adapter.Scope
	network   *protocolNetwork
}

func newSystemTransports(ctx context.Context, documents []json.RawMessage) (systemTransports, error) {
	registry := outbound.NewRegistry()
	shadowsocks.RegisterOutbound(registry)
	vmess.RegisterOutbound(registry)
	vless.RegisterOutbound(registry)
	trojan.RegisterOutbound(registry)
	hysteria2.RegisterOutbound(registry)
	anytls.RegisterOutbound(registry)

	network := &protocolNetwork{finder: control.NewDefaultInterfaceFinder()}
	ctx = pause.WithDefaultManager(service.ContextWithDefaultRegistry(ctx))
	ctx = service.ContextWith[option.OutboundOptionsRegistry](ctx, registry)
	ctx = service.ContextWith[adapter.NetworkManager](ctx, network)
	logger := log.NewNOPFactory().Logger()
	scope := adapter.NewScope(ctx, logger)
	ctx = scope.Context()
	clients := &protocolClients{available: make(map[string]adapter.Outbound), rejected: make(map[string]error),
		scope: scope, network: network}
	seen := make(map[string]bool)
	for _, document := range documents {
		tag, kind, err := describeOutbound(document)
		if err != nil || tag == "" || tag == "reject" || seen[tag] {
			clients.close()
			return nil, fmt.Errorf("invalid or duplicate system outbound tag %q", tag)
		}
		seen[tag] = true
		if kind == "direct" && tag == "direct" {
			var fields map[string]json.RawMessage
			if err := json.Unmarshal(document, &fields); err == nil && len(fields) == 2 {
				continue
			}
			clients.rejected[tag] = fmt.Errorf("custom direct transport settings are unsupported")
			continue
		}
		client, err := createProtocolClient(ctx, registry, logger, document)
		if err != nil {
			clients.rejected[tag] = fmt.Errorf("%s: %w", kind, err)
			continue
		}
		clients.available[tag] = client
		clients.order = append(clients.order, tag)
	}
	return clients, nil
}

func createProtocolClient(ctx context.Context, registry *outbound.Registry, logger log.ContextLogger, data json.RawMessage) (adapter.Outbound, error) {
	var configuration option.Outbound
	if err := singjson.UnmarshalContext(ctx, data, &configuration); err != nil {
		return nil, err
	}

	serverOptions, ok := configuration.Options.(option.ServerOptionsWrapper)
	if !ok {
		return nil, fmt.Errorf("missing server settings")
	}
	server := serverOptions.TakeServerOptions()
	address, err := netip.ParseAddr(server.Server)
	if err != nil || !address.Is4() || !address.IsGlobalUnicast() || captureIPv4.Contains(address) {
		return nil, fmt.Errorf("an IPv4 server address outside the tunnel is required")
	}
	if server.ServerPort == 0 {
		return nil, fmt.Errorf("server_port is required")
	}

	dialOptions, ok := configuration.Options.(option.DialerOptionsWrapper)
	if !ok {
		return nil, fmt.Errorf("missing dialer options")
	}
	dial := dialOptions.TakeDialerOptions()
	switch {
	case dial.Detour != "":
		return nil, fmt.Errorf("detour is unsupported in system mode")
	case dial.BindInterface != "" || dial.Inet4BindAddress != nil || dial.Inet6BindAddress != nil:
		return nil, fmt.Errorf("manual interface or source address binding is unsupported in system mode")
	case dial.NetNs != "" || dial.ProtectPath != "" || dial.NetworkStrategy != nil || len(dial.NetworkType) != 0 || len(dial.FallbackNetworkType) != 0:
		return nil, fmt.Errorf("custom network selection is unsupported in system mode")
	}
	if settings, ok := configuration.Options.(*option.Hysteria2OutboundOptions); ok && settings.Realm != nil {
		return nil, fmt.Errorf("hysteria2 realm requires an additional HTTP and DNS client")
	}
	return registry.CreateOutbound(ctx, nil, logger, configuration.Tag, configuration.Type, configuration.Options)
}

func (p *protocolClients) routes() map[string]bool {
	tags := make(map[string]bool, len(p.available))
	for tag := range p.available {
		tags[tag] = true
	}
	return tags
}

func (p *protocolClients) errors() map[string]error { return p.rejected }

func (p *protocolClients) start(finder control.InterfaceFinder, bind control.Func) error {
	p.network.finder, p.network.bind = finder, bind
	for _, stage := range adapter.ListStartStages {
		for _, tag := range p.order {
			if service, ok := p.available[tag].(adapter.Lifecycle); ok {
				if err := p.scope.Start(tag, service, stage); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func (p *protocolClients) dial(ctx context.Context, network, tag string, destination M.Socksaddr) (net.Conn, error) {
	client := p.available[tag]
	if client == nil {
		return nil, fmt.Errorf("outbound %q is unavailable", tag)
	}
	if !slices.Contains(client.Network(), network) {
		return nil, fmt.Errorf("%s on route %q (%s): %w", network, tag, client.Type(), errUnsupportedNetwork)
	}
	if network == "tcp" {
		return client.DialContext(ctx, network, destination)
	}
	packet, err := client.ListenPacket(ctx, destination)
	if err != nil {
		return nil, err
	}
	return &boundDatagramConn{BindPacketConn: bufio.NewBindPacketConn(packet, destination)}, nil
}

func (p *protocolClients) close() { _ = p.scope.Close() }

// The protocol library gets socket binding and interface discovery from the
// already running native TUN. No second router or system monitor is created.
type protocolNetwork struct {
	finder control.InterfaceFinder
	bind   control.Func
}

func (n *protocolNetwork) Start(adapter.StartStage, *adapter.Scope) error     { return nil }
func (n *protocolNetwork) Initialize([]adapter.RuleSet)                       {}
func (n *protocolNetwork) InterfaceFinder() control.InterfaceFinder           { return n.finder }
func (n *protocolNetwork) UpdateInterfaces() error                            { return nil }
func (n *protocolNetwork) DefaultNetworkInterface() *adapter.NetworkInterface { return nil }
func (n *protocolNetwork) NetworkInterfaces() []adapter.NetworkInterface      { return nil }
func (n *protocolNetwork) NetworkEnvironment() uint64                         { return 0 }
func (n *protocolNetwork) AutoDetectInterface() bool                          { return true }
func (n *protocolNetwork) AutoDetectInterfaceFunc() control.Func {
	return func(network, address string, conn syscall.RawConn) error {
		if n.bind == nil {
			return fmt.Errorf("outbound interface is unavailable")
		}
		return n.bind(network, address, conn)
	}
}
func (n *protocolNetwork) ProtectFunc() control.Func              { return nil }
func (n *protocolNetwork) DefaultOptions() adapter.NetworkOptions { return adapter.NetworkOptions{} }
func (n *protocolNetwork) RegisterAutoRedirectOutputMark(uint32) error {
	return fmt.Errorf("output marks are unsupported")
}
func (n *protocolNetwork) AutoRedirectOutputMark() uint32                { return 0 }
func (n *protocolNetwork) AutoRedirectOutputMarkFunc() control.Func      { return nil }
func (n *protocolNetwork) NetworkMonitor() tun.NetworkUpdateMonitor      { return nil }
func (n *protocolNetwork) InterfaceMonitor() tun.DefaultInterfaceMonitor { return nil }
func (n *protocolNetwork) PackageManager() tun.PackageManager            { return nil }
func (n *protocolNetwork) NeedWIFIState() bool                           { return false }
func (n *protocolNetwork) WIFIState() adapter.WIFIState                  { return adapter.WIFIState{} }
func (n *protocolNetwork) UpdateWIFIState(context.Context)               {}
func (n *protocolNetwork) ResetNetwork(context.Context)                  {}
func (n *protocolNetwork) FlushSystemDNSCache()                          {}
