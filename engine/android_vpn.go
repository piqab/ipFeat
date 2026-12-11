//go:build android

package engine

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"slices"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing-tun/gtcpip/header"
	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/bufio"
	"github.com/sagernet/sing/common/control"
	"github.com/sagernet/sing/common/logger"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"golang.org/x/sys/unix"
)

// AndroidHooks maps the native socket and route events onto the platform VPN service.
type AndroidHooks interface {
	Protect(fd int) bool
	Owner(transport int, source, destination string) string
	Ask(identity, destination string, every bool) string
}

type androidConfiguration struct {
	Outbounds  []json.RawMessage `json:"outbounds"`
	Domains    []systemMatch     `json:"domains"`
	Rules      androidRules      `json:"rules"`
	Activation AndroidActivation `json:"activation"`
	expires    int64
}

type androidPrompt struct {
	done  chan struct{}
	route string
}

// AndroidVPN owns a single TUN plus its outbound protocol clients.
type AndroidVPN struct {
	ctx          context.Context
	cancel       context.CancelFunc
	device       tun.Tun
	stack        tun.Stack
	stackStarted bool
	runtime      androidRuntimeStore
	flows        androidActiveFlows
	traffic      androidTraffic
	journal      androidConnectionLog
	dialer       net.Dialer
	resolver     *tunnelDNS
	serviceDNS   netip.AddrPort
	hooks        AndroidHooks
	prompts      map[string]*androidPrompt
	promptLock   sync.Mutex
	slots        chan struct{}
}

func decodeAndroidConfiguration(ctx context.Context, data string, strict bool) (androidConfiguration, systemTransports, error) {
	var config androidConfiguration
	if err := json.Unmarshal([]byte(data), &config); err != nil {
		return config, nil, err
	}
	config.expires = AndroidActivationExpiration(config.Activation)
	if config.expires == 0 {
		config.Outbounds = nil
		config.Rules.restrictToBasic()
		for i := range config.Domains {
			config.Domains[i].Outbound = androidBasicRoute(config.Domains[i].Outbound)
		}
	}
	transports, err := newSystemTransports(ctx, config.Outbounds)
	if err != nil {
		return config, nil, err
	}
	config.Rules.available = androidAvailableRoutes(transports)
	rejected := transports.errors()
	if strict {
		for tag, rejection := range rejected {
			transports.close()
			return config, nil, fmt.Errorf("route %q: %w", tag, rejection)
		}
	}
	for i := range config.Domains {
		rule := &config.Domains[i]
		if rule.Action != "route" || len(rule.Domain)+len(rule.Suffix) == 0 || rule.Outbound == "" {
			transports.close()
			return config, nil, errors.New("Недопустимое доменное правило")
		}
		if !strict && config.Rules.usable(rule.Outbound) == "reject" {
			// Keep the destination match and block it if the stored outbound disappeared.
			rule.Outbound = "reject"
		}
		if err := rule.compile(config.Rules.available, rejected); err != nil {
			transports.close()
			return config, nil, err
		}
	}
	slices.SortStableFunc(config.Domains, func(first, second systemMatch) int {
		size := func(rule systemMatch) int {
			if len(rule.Domain) > 0 {
				return len(rule.Domain[0])
			}
			return len(rule.Suffix[0]) + 1
		}
		return cmp.Compare(size(second), size(first))
	})

	return config, transports, nil
}

func ValidateAndroidConfiguration(data string) error {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	_, transports, err := decodeAndroidConfiguration(ctx, data, true)
	if transports != nil {
		transports.close()
	}
	return err
}

func StartAndroidVPN(fd int, configJSON, resolverIP, serviceDNSIP string, hooks AndroidHooks, connectionLog bool) (_ *AndroidVPN, err error) {
	ctx, cancel := context.WithCancel(context.Background())
	h := &AndroidVPN{ctx: ctx, cancel: cancel, hooks: hooks, prompts: make(map[string]*androidPrompt), slots: make(chan struct{}, 32)}
	h.journal.setEnabled(connectionLog)
	ownedFD := fd
	defer func() {
		if err != nil {
			h.Close()
			if ownedFD >= 0 {
				_ = unix.Close(ownedFD)
			}
		}
	}()
	address, err := netip.ParseAddr(resolverIP)
	if err != nil || !address.Is4() || !address.IsGlobalUnicast() || captureIPv4.Contains(address) {
		return nil, errors.New("Нужен IPv4-адрес DNS активной сети")
	}
	localDNS, err := netip.ParseAddr(serviceDNSIP)
	if err != nil || !localDNS.Is4() || !localDNS.IsGlobalUnicast() || localDNS == address {
		return nil, errors.New("Некорректный адрес служебного DNS ipFeat")
	}
	h.serviceDNS = netip.AddrPortFrom(localDNS, 53)
	h.dialer.Control = func(_, _ string, raw syscall.RawConn) error {
		protected := false
		if err := raw.Control(func(fd uintptr) { protected = hooks.Protect(int(fd)) }); err != nil {
			return err
		}
		if !protected {
			return errors.New("Android не смог защитить исходящий сокет контроля приложений")
		}
		return nil
	}
	if err = h.reloadConfiguration(configJSON, false); err != nil {
		return nil, err
	}
	h.resolver = &tunnelDNS{server: M.SocksaddrFrom(address, 53), names: make(map[netip.Addr]dnsName)}
	h.resolver.connect = h.dialSystemDNS
	options := tun.Options{FileDescriptor: fd, MTU: 1500, Inet4Address: []netip.Prefix{captureIPv4},
		Inet6Address:              []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9876::1/126")},
		EXP_ExternalConfiguration: true, Logger: logger.NOP()}
	h.device, err = tun.New(options)
	if err != nil {
		return nil, err
	}
	ownedFD = -1
	h.stack, err = tun.NewStack("gvisor", tun.StackOptions{Context: ctx, Tun: h.device, TunOptions: options,
		UDPTimeout: 90 * time.Second, UDPMapping: tun.NATMappingAddressAndPortDependent,
		Handler: h, Logger: logger.NOP()})
	if err != nil {
		return nil, err
	}
	if err = h.device.Start(); err != nil {
		return nil, err
	}
	if err = h.stack.Start(); err != nil {
		return nil, err
	}
	h.stackStarted = true
	go h.traffic.run(h.ctx)
	return h, nil
}

func (h *AndroidVPN) ReloadConfiguration(data string) error {
	return h.reloadConfiguration(data, true)
}

func (h *AndroidVPN) reloadConfiguration(data string, strict bool) error {
	config, transports, err := decodeAndroidConfiguration(h.ctx, data, strict)
	if err != nil {
		return err
	}
	if err := transports.start(control.NewDefaultInterfaceFinder(), h.dialer.Control); err != nil {
		transports.close()
		return err
	}
	runtime := &androidRuntime{transports: transports, domains: config.Domains, expires: config.expires}
	config.Rules.serviceDNS = h.serviceDNS
	runtime.rules.Store(&config.Rules)
	h.flows.apply(&config.Rules)
	h.runtime.swap(runtime)
	return nil
}

func (h *AndroidVPN) UpdateRules(data string) error {
	var rules androidRules
	if err := json.Unmarshal([]byte(data), &rules); err != nil {
		return err
	}
	runtime := h.runtime.acquire()
	if runtime == nil {
		return errors.New("App control is stopped")
	}
	defer h.runtime.release(runtime)
	if !runtime.advanced() {
		rules.restrictToBasic()
	}
	rules.available = runtime.rules.Load().available
	rules.serviceDNS = h.serviceDNS
	h.flows.apply(&rules)
	runtime.rules.Store(&rules)
	return nil
}

func (h *AndroidVPN) DialProvisioningSSH(ctx context.Context, network, address string) (net.Conn, error) {
	return h.dialer.DialContext(ctx, network, address)
}

func (h *AndroidVPN) Close() {
	h.cancel()
	h.flows.apply(nil)
	if h.stackStarted {
		_ = h.stack.Close()
	}
	if h.device != nil {
		_ = h.device.Close()
	}
	h.runtime.swap(nil)
}

func (h *AndroidVPN) JudgeFlow(network uint8, source netip.AddrPort, dst netip.AddrPort, _ []byte) tun.FlowVerdict {
	if !dst.Addr().Is4() ||
		network != uint8(header.TCPProtocolNumber) && network != uint8(header.UDPProtocolNumber) {
		h.logUnsupportedFlow(network, source, dst)
		// The Android engine can route TCP and UDP. Accepting ICMP here
		// makes the userspace stack synthesize a reply without reaching the host.
		return tun.FlowVerdict{Action: tun.ActionReject}
	}
	if network == uint8(header.UDPProtocolNumber) && dst.Port() == 53 {
		return tun.FlowVerdict{Action: tun.ActionHijackDNS}
	}
	return tun.FlowVerdict{Action: tun.ActionAccept}
}

func (h *AndroidVPN) logUnsupportedFlow(network uint8, source, destination netip.AddrPort) {
	if !h.journal.enabled.Load() {
		return
	}
	owner, protocol := "", fmt.Sprintf("IP/%d", network)
	switch network {
	case uint8(header.TCPProtocolNumber):
		owner, protocol = h.hooks.Owner(int(network), source.String(), destination.String()), "TCP"
	case uint8(header.UDPProtocolNumber):
		owner, protocol = h.hooks.Owner(int(network), source.String(), destination.String()), "UDP"
	}
	reason := "unsupported_protocol"
	if !destination.Addr().Is4() {
		reason = "unsupported_ipv6"
	}
	runtime := h.runtime.acquire()
	if runtime == nil {
		return
	}
	defer h.runtime.release(runtime)
	trace := h.traceConnection(runtime, owner, protocol, M.SocksaddrFromNetIP(destination))
	trace.route(androidRouteDecision{"reject", reason}, "blocked")
}

func (h *AndroidVPN) identify(network int, source, destination M.Socksaddr) string {
	return h.hooks.Owner(network, source.String(), destination.String())
}

func (h *AndroidVPN) choose(runtime *androidRuntime, ctx context.Context, identity, domain string, destination M.Socksaddr) androidRouteDecision {
	decision := runtime.rules.Load().choose(identity, destination.AddrPort(), func() string {
		if domain == "" {
			domain = h.resolver.name(destination.Addr)
		}
		flow := managedFlow{destination: destination.AddrPort(), domain: domain}
		for _, rule := range runtime.domains {
			if rule.matches(flow) {
				return rule.Outbound
			}
		}
		return ""
	}, func(every bool) string {
		return h.ask(ctx, identity, destination.String(), every)
	})
	if !runtime.advanced() && androidBasicRoute(decision.route) != decision.route {
		return androidRouteDecision{"reject", "unavailable"}
	}
	return decision
}

func (h *AndroidVPN) ask(ctx context.Context, identity, destination string, every bool) string {
	key := identity
	if key == "" {
		address, _, err := net.SplitHostPort(destination)
		if err != nil {
			address = destination
		}
		key = address
	}
	if every {
		select {
		case h.slots <- struct{}{}:
			defer func() { <-h.slots }()
		default:
			return ""
		}
		return h.hooks.Ask(identity, destination, true)
	}
	h.promptLock.Lock()
	pending := h.prompts[key]
	if pending == nil {
		select {
		case h.slots <- struct{}{}:
		default:
			h.promptLock.Unlock()
			return ""
		}
		pending = &androidPrompt{done: make(chan struct{})}
		h.prompts[key] = pending
		go func() {
			defer func() { <-h.slots }()
			route := h.hooks.Ask(identity, destination, false)
			h.promptLock.Lock()
			pending.route = route
			delete(h.prompts, key)
			close(pending.done)
			h.promptLock.Unlock()
		}()
	}
	h.promptLock.Unlock()
	select {
	case <-ctx.Done():
		return ""
	case <-h.ctx.Done():
		return ""
	case <-pending.done:
		return pending.route
	}
}

func (h *AndroidVPN) dial(runtime *androidRuntime, ctx context.Context, network, route string, destination M.Socksaddr) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	switch route {
	case "", "reject":
		return nil, fmt.Errorf("blocked by ipFeat")
	case "direct":
		return h.dialer.DialContext(ctx, network+"4", destination.String())
	default:
		if !runtime.advanced() {
			return nil, errors.New("Android activation required")
		}
		deadline := time.Unix(runtime.expires, 0)
		dialContext, stopDial := context.WithDeadline(ctx, deadline)
		defer stopDial()
		remote, err := runtime.transports.dial(dialContext, network, route, destination)
		if err != nil {
			return nil, err
		}
		return remote, nil
	}
}

func (h *AndroidVPN) TopTraffic() AndroidTopTraffic {
	return h.traffic.topApp()
}

func (h *AndroidVPN) TrafficSnapshot() []AndroidTrafficSample {
	return h.traffic.snapshot()
}

func (h *AndroidVPN) SetConnectionLog(enabled bool) {
	h.journal.setEnabled(enabled)
}

func (h *AndroidVPN) DrainConnectionLog() []AndroidConnectionEvent {
	return h.journal.drain()
}

func (h *AndroidVPN) traceConnection(runtime *androidRuntime, owner, protocol string, destination M.Socksaddr) *androidTrace {
	if !h.journal.enabled.Load() {
		return nil
	}
	configured := runtime.rules.Load().configuredRoute(owner, destination.AddrPort())
	return h.journal.begin(owner, protocol, destination.String(), configured)
}

func (h *AndroidVPN) openMeasuredRoute(runtime *androidRuntime, ctx context.Context, network, owner, domain string, destination M.Socksaddr, trace *androidTrace) (net.Conn, *androidTrafficCounter, func(), error) {
	decision := h.choose(runtime, ctx, owner, domain, destination)
	if err := ctx.Err(); err != nil {
		return nil, nil, nil, err
	}
	if decision.route == "reject" {
		h.traffic.blocked(owner, decision)
		trace.route(decision, "blocked")
		return nil, nil, nil, fmt.Errorf("blocked by ipFeat")
	}
	trace.route(decision, "connecting")
	counter := h.traffic.start(owner, decision)
	conn, err := h.dial(runtime, ctx, network, decision.route, destination)
	h.traffic.dialed(counter, err == nil, err != nil && ctx.Err() == nil)
	if err != nil {
		return nil, counter, nil, err
	}
	trace.route(decision, "connected")
	stopExpiry := func() {}
	if decision.route != "direct" {
		timer := time.AfterFunc(time.Until(time.Unix(runtime.expires, 0)), closeAndroidConnection(conn))
		stopExpiry = func() { timer.Stop() }
	}
	return conn, counter, stopExpiry, nil
}

func (h *AndroidVPN) recordEarlyBlock(owner string, destination netip.AddrPort, trace *androidTrace) {
	if reason := h.flows.blockReason(owner, destination); reason != "" {
		decision := androidRouteDecision{"reject", reason}
		h.traffic.blocked(owner, decision)
		trace.route(decision, "blocked")
	}
}

func androidTrafficFailed(ctx context.Context, err error) bool {
	return err != nil && ctx.Err() == nil && !errors.Is(err, io.EOF) && !errors.Is(err, net.ErrClosed)
}

type androidDNSOwnerKey struct{}

type androidDNSOwner struct {
	name  string
	trace *androidTrace
}

func (h *AndroidVPN) dialSystemDNS(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	owner, measured := ctx.Value(androidDNSOwnerKey{}).(androidDNSOwner)
	if !measured {
		return h.dialer.DialContext(ctx, network+"4", destination.String())
	}
	decision := androidRouteDecision{"system_dns", "dns"}
	owner.trace.route(decision, "connecting")
	counter := h.traffic.start(owner.name, decision)
	conn, err := h.dialer.DialContext(ctx, network+"4", destination.String())
	h.traffic.dialed(counter, err == nil, err != nil && ctx.Err() == nil)
	if err != nil {
		return nil, err
	}
	owner.trace.route(decision, "connected")
	return measureAndroidDNSConn(conn, counter, sync.OnceFunc(func() { h.traffic.end(counter, false) }), owner.trace), nil
}

func androidRouteCounts(main *atomic.Int64, extra []N.CountFunc) []N.CountFunc {
	return append(extra, func(n int64) { main.Add(n) })
}

func closeAndroidConnection(conn interface{ Close() error }) func() {
	return func() { _ = conn.Close() }
}

func (h *AndroidVPN) NewConnectionEx(ctx context.Context, conn net.Conn, source, destination M.Socksaddr, onClose N.CloseHandlerFunc) {
	defer conn.Close()
	var err error
	if onClose != nil {
		defer func() { onClose(err) }()
	}
	runtime := h.runtime.acquire()
	if runtime == nil {
		return
	}
	defer h.runtime.release(runtime)
	owner := h.identify(6, source, destination)
	trace := h.traceConnection(runtime, owner, "TCP", destination)
	ctx, untrack := h.flows.track(ctx, owner, destination.AddrPort())
	defer untrack()
	defer func() {
		cause := err
		if !androidTrafficFailed(ctx, cause) {
			cause = nil
		}
		trace.end(cause, ctx.Err() != nil)
	}()
	if ctx.Err() != nil {
		h.recordEarlyBlock(owner, destination.AddrPort(), trace)
		return
	}
	stopOnBlock := context.AfterFunc(ctx, closeAndroidConnection(conn))
	defer stopOnBlock()
	if destination.Port == 53 {
		ctx = context.WithValue(ctx, androidDNSOwnerKey{}, androidDNSOwner{owner, trace})
		err = h.resolver.serveTCPWithPolicy(ctx, conn, h.resolver.server, h.dnsPolicy(runtime, ctx, owner, destination, trace))
		return
	}
	var domain string
	if len(runtime.domains) > 0 && !isAndroidLocal(destination.Addr) {
		conn, domain = sniffTCPDomain(ctx, conn)
	}
	remote, counter, stopExpiry, err := h.openMeasuredRoute(runtime, ctx, "tcp", owner, domain, destination, trace)
	if err != nil {
		return
	}
	defer func() { h.traffic.end(counter, androidTrafficFailed(ctx, err)) }()
	defer stopExpiry()
	defer remote.Close()
	stopRemote := context.AfterFunc(ctx, closeAndroidConnection(remote))
	defer stopRemote()
	if ctx.Err() != nil {
		return
	}
	measured := bufio.NewCounterConn(remote, androidRouteCounts(&counter.down, trace.counts(true)),
		androidRouteCounts(&counter.up, trace.counts(false)))
	err = bufio.CopyConn(ctx, conn, measured)
}

func (h *AndroidVPN) NewPacketConnectionEx(ctx context.Context, conn N.PacketConn, source, destination M.Socksaddr, onClose N.CloseHandlerFunc) {
	defer conn.Close()
	var err error
	if onClose != nil {
		defer func() { onClose(err) }()
	}
	runtime := h.runtime.acquire()
	if runtime == nil {
		return
	}
	defer h.runtime.release(runtime)
	owner := h.identify(17, source, destination)
	trace := h.traceConnection(runtime, owner, "UDP", destination)
	ctx, untrack := h.flows.track(ctx, owner, destination.AddrPort())
	defer untrack()
	defer func() {
		cause := err
		if !androidTrafficFailed(ctx, cause) {
			cause = nil
		}
		trace.end(cause, ctx.Err() != nil)
	}()
	if ctx.Err() != nil {
		h.recordEarlyBlock(owner, destination.AddrPort(), trace)
		return
	}
	stopOnBlock := context.AfterFunc(ctx, closeAndroidConnection(conn))
	defer stopOnBlock()
	var domain string
	var captured [][]byte
	if len(runtime.domains) > 0 && !isAndroidLocal(destination.Addr) {
		domain, captured = sniffUDPDomain(ctx, conn)
	}
	remote, counter, stopExpiry, err := h.openMeasuredRoute(runtime, ctx, "udp", owner, domain, destination, trace)
	if err != nil {
		return
	}
	defer func() { h.traffic.end(counter, androidTrafficFailed(ctx, err)) }()
	defer stopExpiry()
	defer remote.Close()
	stopRemote := context.AfterFunc(ctx, closeAndroidConnection(remote))
	defer stopRemote()
	if ctx.Err() != nil {
		return
	}
	for _, packet := range captured {
		n, writeErr := remote.Write(packet)
		counter.up.Add(int64(n))
		if trace != nil {
			trace.up.Add(int64(n))
		}
		if writeErr != nil {
			err = writeErr
			return
		}
	}
	measured := bufio.NewCounterPacketConn(bufio.NewUnbindPacketConnWithAddr(remote, destination),
		androidRouteCounts(&counter.down, trace.counts(true)), androidRouteCounts(&counter.up, trace.counts(false)))
	err = bufio.CopyPacketConn(ctx, conn, measured)
}

func (h *AndroidVPN) NewDNSPacket(packet []byte, source, destination M.Socksaddr, writer N.PacketWriter) {
	if len(packet) > 4096 || h.ctx.Err() != nil {
		return
	}
	select {
	case h.slots <- struct{}{}:
	default:
		return
	}
	input := append([]byte(nil), packet...)
	go func() {
		defer func() { <-h.slots }()
		runtime := h.runtime.acquire()
		if runtime == nil {
			return
		}
		defer h.runtime.release(runtime)
		owner := h.identify(17, source, destination)
		trace := h.traceConnection(runtime, owner, "DNS/UDP", destination)
		ctx, untrack := h.flows.track(h.ctx, owner, destination.AddrPort())
		defer untrack()
		defer func() { trace.end(nil, ctx.Err() != nil) }()
		if ctx.Err() != nil {
			h.recordEarlyBlock(owner, destination.AddrPort(), trace)
			return
		}
		ctx = context.WithValue(ctx, androidDNSOwnerKey{}, androidDNSOwner{owner, trace})
		answer := h.resolver.replyPacketWithPolicy(ctx, input, h.resolver.server, h.dnsPolicy(runtime, ctx, owner, destination, trace))
		if len(answer) > 0 && ctx.Err() == nil {
			_ = writer.WritePacket(buf.As(answer), destination)
		}
	}()
}

func (h *AndroidVPN) dnsPolicy(runtime *androidRuntime, ctx context.Context, owner string, destination M.Socksaddr, trace *androidTrace) func(string) bool {
	return func(domain string) bool {
		decision := h.choose(runtime, ctx, owner, domain, destination)
		if decision.route == "reject" {
			if ctx.Err() == nil {
				h.traffic.blocked(owner, decision)
				trace.route(decision, "blocked")
			}
			return false
		}
		return true
	}
}
