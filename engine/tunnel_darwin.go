//go:build darwin && !ios

package engine

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"sort"
	"sync"
	"time"

	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing-tun/gtcpip/header"
	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/bufio"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
)

func CheckTunnelDNS(ctx context.Context, proxy *Proxy, config TunnelConfig) error {
	config.PolicyPath = ""
	config.PolicyAck = ""
	handler, _, cleanup, err := prepareSystemNetwork(ctx, proxy, config)
	if err != nil {
		return err
	}
	defer cleanup()
	return handler.probeDNS(ctx, "before switching")
}

func RunTunnel(ctx context.Context, proxy *Proxy, config TunnelConfig, ready func() error) error {
	handler, options, cleanup, err := prepareSystemNetwork(ctx, proxy, config)
	if err != nil {
		return err
	}
	defer cleanup()
	if err := handler.probeDNS(ctx, "before TUN"); err != nil {
		return err
	}
	device, err := tun.New(options)
	if err != nil {
		return fmt.Errorf("open TUN: %w", err)
	}
	defer device.Close()
	stack, err := tun.NewStack("system", tun.StackOptions{
		Context: ctx, Tun: device, TunOptions: options, UDPTimeout: 90 * time.Second,
		Handler: handler, Logger: logger.NOP(), ForwarderBindInterface: true, InterfaceFinder: options.InterfaceFinder,
	})
	if err != nil {
		return err
	}
	defer stack.Close()
	if err := stack.Start(); err != nil {
		return fmt.Errorf("start TUN stack: %w", err)
	}
	if err := device.Start(); err != nil {
		return fmt.Errorf("start TUN routes: %w", err)
	}
	if err := handler.probeDNS(ctx, "after TUN"); err != nil {
		return err
	}
	if err := ready(); err != nil {
		return err
	}
	<-ctx.Done()
	return nil
}

func prepareSystemNetwork(ctx context.Context, proxy *Proxy, config TunnelConfig) (*systemTunnel, tun.Options, func(), error) {
	if os.Geteuid() != 0 {
		return nil, tun.Options{}, nil, errors.New("the system engine must be started by the network service")
	}
	log := logger.NOP()
	finder := control.NewDefaultInterfaceFinder()
	network, err := tun.NewNetworkUpdateMonitor(log)
	if err != nil {
		return nil, tun.Options{}, nil, err
	}
	if err := network.Start(); err != nil {
		network.Close()
		return nil, tun.Options{}, nil, err
	}
	ctx, cancel := context.WithCancel(ctx)
	var interfaces tun.DefaultInterfaceMonitor
	cleanup := func() {
		cancel()
		if interfaces != nil {
			interfaces.Close()
		}
		network.Close()
	}
	ready := false
	defer func() {
		if !ready {
			cleanup()
		}
	}()
	interfaces, err = tun.NewDefaultInterfaceMonitor(network, log, tun.DefaultInterfaceMonitorOptions{InterfaceFinder: finder})
	if err != nil {
		return nil, tun.Options{}, nil, err
	}
	if err := interfaces.Start(); err != nil {
		return nil, tun.Options{}, nil, err
	}
	interfaceName := tun.CalculateInterfaceName("")
	if interfaces.DefaultInterface() == nil || interfaceName == "utun" {
		return nil, tun.Options{}, nil, errors.New("a default network interface is required")
	}
	dialer := &net.Dialer{Control: control.BindToInterfaceFunc(finder, func(_ string, address string) (string, int, error) {
		if destination, err := netip.ParseAddrPort(address); err == nil {
			if route := localInterface(finder, interfaceName, destination.Addr()); route != nil {
				return route.Name, route.Index, nil
			}
		}
		current := interfaces.DefaultInterface()
		if current == nil || current.Name == interfaceName {
			return "", 0, errors.New("no external interface")
		}
		return current.Name, current.Index, nil
	})}
	if proxy.transports != nil {
		if err := proxy.transports.start(finder, dialer.Control); err != nil {
			return nil, tun.Options{}, nil, err
		}
	}
	handler := &systemTunnel{
		ctx: ctx, proxy: proxy, dialer: dialer,
		isLocal: func(address netip.Addr) bool {
			return localAddress(address) || localInterface(finder, interfaceName, address) != nil
		},
		dnsSlots: make(chan struct{}, 64),
	}
	if config.PolicyPath != "" {
		handler.live = &liveSystemPolicy{path: config.PolicyPath, ack: config.PolicyAck,
			promptSocket: config.PromptSocket, routes: proxy.systemRoutes, rejected: proxy.rejectedRoutes}
		if err := handler.live.reload(); err != nil {
			return nil, tun.Options{}, nil, err
		}
		handler.prompts = &systemPrompts{ctx: ctx, pending: make(map[string]*waitingPrompt)}
		for tag := range handler.live.routes {
			if tag != "reject" {
				handler.prompts.routes = append(handler.prompts.routes, tag)
			}
		}
		sort.Strings(handler.prompts.routes)
		go handler.live.watch(ctx)
	}
	resolver := &tunnelDNS{
		server: M.SocksaddrFromNetIP(config.DNS),
		names:  make(map[netip.Addr]dnsName),
	}
	handler.dnsDirect = config.DNSDirect
	resolver.connect = handler.dialDNS
	handler.dns = resolver
	options := tun.Options{
		Name: interfaceName, Inet4Address: []netip.Prefix{captureIPv4},
		Inet6Address: []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9876::1/126")},
		MTU:          1500, AutoRoute: true, StrictRoute: true, DNSMode: tun.DNSModeHijack,
		Inet4RouteExcludeAddress: []netip.Prefix{netip.MustParsePrefix("255.255.255.255/32")},
		InterfaceFinder:          finder, InterfaceMonitor: interfaces, Logger: log,
	}
	ready = true
	return handler, options, cleanup, nil
}

func (h *systemTunnel) probeDNS(ctx context.Context, stage string) error {
	decision, err := h.dnsRoute(ctx, h.dns.server)
	if err != nil {
		return fmt.Errorf("DNS check %s: %w", stage, err)
	}
	if err := h.dns.checkResolver(ctx); err != nil {
		return fmt.Errorf("DNS check %s on route %q: %w", stage, decision.Route, err)
	}
	return nil
}

func localAddress(ip netip.Addr) bool {
	return ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsMulticast() || ip.IsLoopback()
}

func localInterface(finder *control.DefaultInterfaceFinder, ourName string, address netip.Addr) *control.Interface {
	bestBits := -1
	var best *control.Interface
	for _, candidate := range finder.Interfaces() {
		if candidate.Name == ourName || candidate.Flags&net.FlagUp == 0 || candidate.Flags&net.FlagLoopback != 0 {
			continue
		}
		for _, prefix := range candidate.Addresses {
			if prefix.Contains(address) && prefix.Bits() > bestBits {
				best = &candidate
				bestBits = prefix.Bits()
			}
		}
	}
	return best
}

type systemTunnel struct {
	ctx               context.Context
	proxy             *Proxy
	dialer            *net.Dialer
	isLocal           func(netip.Addr) bool
	dns               *tunnelDNS
	dnsDirect         bool
	dnsSlots          chan struct{}
	live              *liveSystemPolicy
	prompts           *systemPrompts
	unsupportedLogged sync.Map
}

func (h *systemTunnel) JudgeFlow(network uint8, _ netip.AddrPort, dst netip.AddrPort, _ []byte) tun.FlowVerdict {
	if dst.Addr().Is6() {
		return tun.FlowVerdict{Action: tun.ActionReject}
	}
	if network == uint8(header.UDPProtocolNumber) && dst.Port() == 53 {
		return tun.FlowVerdict{Action: tun.ActionHijackDNS}
	}
	return tun.FlowVerdict{Action: tun.ActionAccept}
}

func (h *systemTunnel) dnsDestination(destination M.Socksaddr) M.Socksaddr {
	if !captureIPv4.Contains(destination.Addr) && h.isLocal(destination.Addr) {
		// Keep requests to a local resolver on the same local route.
		return destination
	}
	return h.dns.server
}

func (h *systemTunnel) NewDNSPacket(payload []byte, source M.Socksaddr, destination M.Socksaddr, writer N.PacketWriter) {
	if len(payload) > 4096 || h.ctx.Err() != nil {
		return
	}
	select {
	case h.dnsSlots <- struct{}{}:
	default:
		return
	}
	input := append([]byte(nil), payload...)
	go func() {
		defer func() { <-h.dnsSlots }()
		if _, err := h.systemDecision(h.ctx, "udp", source, destination, ""); err != nil {
			return
		}
		response := h.dns.replyPacket(h.ctx, input, h.dnsDestination(destination))
		if len(response) != 0 && h.ctx.Err() == nil {
			_ = writer.WritePacket(buf.As(response), destination)
		}
	}()
}

func (h *systemTunnel) route(ctx context.Context, destination M.Socksaddr) (Decision, error) {
	fallback := h.proxy.systemDefault
	domain := ""
	if h.isLocal(destination.Addr) {
		fallback = "direct"
	} else {
		domain = h.dns.name(destination.Addr)
	}
	decision, err := h.proxy.policy.Route(ctx, Flow{
		IP: destination.Addr, Domain: domain, Port: destination.Port,
	}, fallback)
	if err != nil {
		return Decision{}, err
	}
	if decision.Route == "reject" {
		return Decision{}, errors.New("blocked by ipFeat policy")
	}
	return decision, nil
}

func (h *systemTunnel) NewConnectionEx(ctx context.Context, conn net.Conn, source M.Socksaddr, destination M.Socksaddr, onClose N.CloseHandlerFunc) {
	var err error
	defer func() {
		conn.Close()
		if onClose != nil {
			onClose(err)
		}
	}()
	stop := context.AfterFunc(h.ctx, func() { conn.Close() })
	defer stop()
	if destination.Port == 53 {
		if _, err = h.systemDecision(ctx, "tcp", source, destination, ""); err != nil {
			return
		}
		err = h.dns.serveTCP(ctx, conn, h.dnsDestination(destination))
		return
	}
	var remote net.Conn
	var domain string
	if h.live != nil && h.live.current.Load().sniff {
		conn, domain = sniffTCPDomain(ctx, conn)
	}
	remote, err = h.connectFlow(ctx, "tcp", source, destination, domain)
	if err == nil {
		defer remote.Close()
		err = bufio.CopyConn(ctx, conn, remote)
	}
}

func (h *systemTunnel) NewPacketConnectionEx(ctx context.Context, conn N.PacketConn, source M.Socksaddr, destination M.Socksaddr, onClose N.CloseHandlerFunc) {
	var err error
	defer func() {
		conn.Close()
		if onClose != nil {
			onClose(err)
		}
	}()
	stop := context.AfterFunc(h.ctx, func() { conn.Close() })
	defer stop()
	var remote net.Conn
	var domain string
	var captured [][]byte
	if h.live != nil && h.live.current.Load().sniff {
		domain, captured = sniffUDPDomain(ctx, conn)
	}
	remote, err = h.connectFlow(ctx, "udp", source, destination, domain)
	if err == nil {
		defer remote.Close()
		for _, packet := range captured {
			if _, err = remote.Write(packet); err != nil {
				return
			}
		}
		err = bufio.CopyPacketConn(ctx, conn, bufio.NewUnbindPacketConnWithAddr(remote, destination))
	}
}

func (h *systemTunnel) dnsRoute(ctx context.Context, destination M.Socksaddr) (Decision, error) {
	if h.dnsDirect {
		return Decision{Route: "direct"}, nil
	}
	return h.route(ctx, destination)
}

func (h *systemTunnel) dialDNS(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	decision, err := h.dnsRoute(ctx, destination)
	if err != nil {
		return nil, err
	}
	return h.dial(ctx, network, destination, decision)
}

func (h *systemTunnel) connectFlow(ctx context.Context, network string, source, destination M.Socksaddr, domain string) (net.Conn, error) {
	decision, err := h.systemDecision(ctx, network, source, destination, domain)
	if err != nil {
		return nil, err
	}
	return h.dial(ctx, network, destination, decision)
}

func (h *systemTunnel) dial(ctx context.Context, network string, destination M.Socksaddr, decision Decision) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	if decision.Target.IsValid() {
		destination = M.SocksaddrFromNetIP(decision.Target)
	}
	conn, err := h.proxy.dialNetwork(ctx, h.dialer, network, decision.Route, destination)
	if errors.Is(err, errUnsupportedNetwork) {
		if _, logged := h.unsupportedLogged.LoadOrStore([2]string{decision.Route, network}, true); !logged {
			fmt.Fprintln(os.Stderr, "ipFeat:", err)
		}
	}
	return conn, err
}

func (h *systemTunnel) systemDecision(ctx context.Context, network string, source, destination M.Socksaddr, domain string) (Decision, error) {
	if h.live == nil {
		return h.route(ctx, destination)
	}
	local := h.isLocal(destination.Addr)
	if !local && domain == "" {
		domain = h.dns.name(destination.Addr)
	}
	flow := managedFlow{network: network, destination: destination.AddrPort(), local: local, domain: domain,
		owner: socketOwner(network, source.AddrPort(), destination.AddrPort())}
	policy := h.live.current.Load()
	parent := policy.scope(flow.owner)
	decision := policy.match(flow, parent, 0, policy.BeforePrompt)
	if decision.Route == "" {
		request, key := policy.promptFor(flow, parent)
		if local && policy.allowLAN(flow.owner, parent) && !request.Every {
			decision.Route = "direct"
		} else if key != "" {
			reply := h.prompts.ask(ctx, policy.Socket, request, key)
			if !reply.Default {
				decision.Route = nativeRouteTag(reply.Route)
				if local && decision.Route != "reject" {
					decision.Route = "direct"
				}
			} else {
				policy = h.live.current.Load()
				parent = policy.scope(flow.owner)
				decision = policy.match(flow, parent, 0, policy.BeforePrompt)
			}
		}
	}
	if decision.Route == "" {
		decision = policy.match(flow, parent, policy.BeforePrompt, len(policy.Rules))
	}
	if decision.Route == "" {
		decision.Route = h.proxy.systemDefault
		if local {
			decision.Route = "direct"
		}
	}
	if decision.Route == "reject" {
		return Decision{}, errors.New("blocked by ipFeat policy")
	}
	return decision, nil
}
