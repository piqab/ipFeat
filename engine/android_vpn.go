//go:build android

package engine

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"sync"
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
	Outbounds []json.RawMessage `json:"outbounds"`
	Domains   []systemMatch     `json:"domains"`
	Rules     androidRules      `json:"rules"`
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
	dialer       net.Dialer
	resolver     *tunnelDNS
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

func StartAndroidVPN(fd int, configJSON, resolverIP string, hooks AndroidHooks) (_ *AndroidVPN, err error) {
	ctx, cancel := context.WithCancel(context.Background())
	h := &AndroidVPN{ctx: ctx, cancel: cancel, hooks: hooks, prompts: make(map[string]*androidPrompt), slots: make(chan struct{}, 32)}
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
	h.resolver.connect = func(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
		return h.dialer.DialContext(ctx, network+"4", destination.String())
	}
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
	runtime := &androidRuntime{transports: transports, domains: config.Domains}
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
	rules.available = runtime.rules.Load().available
	h.flows.apply(&rules)
	runtime.rules.Store(&rules)
	return nil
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

func (h *AndroidVPN) JudgeFlow(network uint8, _ netip.AddrPort, dst netip.AddrPort, _ []byte) tun.FlowVerdict {
	if !dst.Addr().Is4() ||
		network != uint8(header.TCPProtocolNumber) && network != uint8(header.UDPProtocolNumber) {
		// The Android engine can route TCP and UDP. Accepting ICMP here
		// makes the userspace stack synthesize a reply without reaching the host.
		return tun.FlowVerdict{Action: tun.ActionReject}
	}
	if network == uint8(header.UDPProtocolNumber) && dst.Port() == 53 {
		return tun.FlowVerdict{Action: tun.ActionHijackDNS}
	}
	return tun.FlowVerdict{Action: tun.ActionAccept}
}

func (h *AndroidVPN) identify(network int, source, destination M.Socksaddr) string {
	return h.hooks.Owner(network, source.String(), destination.String())
}

func (h *AndroidVPN) choose(runtime *androidRuntime, ctx context.Context, identity, domain string, destination M.Socksaddr) string {
	return runtime.rules.Load().choose(identity, destination.AddrPort(), func() string {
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
		return runtime.transports.dial(ctx, network, route, destination)
	}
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
	ctx, untrack := h.flows.track(ctx, owner, destination.Addr)
	defer untrack()
	if ctx.Err() != nil {
		return
	}
	stopOnBlock := context.AfterFunc(ctx, closeAndroidConnection(conn))
	defer stopOnBlock()
	if destination.Port == 53 {
		err = h.resolver.serveTCPWithPolicy(ctx, conn, h.resolver.server, h.dnsPolicy(runtime, ctx, owner, destination))
		return
	}
	var domain string
	if len(runtime.domains) > 0 && !isAndroidLocal(destination.Addr) {
		conn, domain = sniffTCPDomain(ctx, conn)
	}
	remote, err := h.dial(runtime, ctx, "tcp", h.choose(runtime, ctx, owner, domain, destination), destination)
	if err != nil {
		return
	}
	defer remote.Close()
	stopRemote := context.AfterFunc(ctx, closeAndroidConnection(remote))
	defer stopRemote()
	if ctx.Err() != nil {
		return
	}
	err = bufio.CopyConn(ctx, conn, remote)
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
	ctx, untrack := h.flows.track(ctx, owner, destination.Addr)
	defer untrack()
	if ctx.Err() != nil {
		return
	}
	stopOnBlock := context.AfterFunc(ctx, closeAndroidConnection(conn))
	defer stopOnBlock()
	var domain string
	var captured [][]byte
	if len(runtime.domains) > 0 && !isAndroidLocal(destination.Addr) {
		domain, captured = sniffUDPDomain(ctx, conn)
	}
	remote, err := h.dial(runtime, ctx, "udp", h.choose(runtime, ctx, owner, domain, destination), destination)
	if err != nil {
		return
	}
	defer remote.Close()
	stopRemote := context.AfterFunc(ctx, closeAndroidConnection(remote))
	defer stopRemote()
	if ctx.Err() != nil {
		return
	}
	for _, packet := range captured {
		if _, err = remote.Write(packet); err != nil {
			return
		}
	}
	err = bufio.CopyPacketConn(ctx, conn, bufio.NewUnbindPacketConnWithAddr(remote, destination))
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
		ctx, untrack := h.flows.track(h.ctx, owner, destination.Addr)
		defer untrack()
		if ctx.Err() != nil {
			return
		}
		answer := h.resolver.replyPacketWithPolicy(ctx, input, h.resolver.server, h.dnsPolicy(runtime, ctx, owner, destination))
		if len(answer) > 0 && ctx.Err() == nil {
			_ = writer.WritePacket(buf.As(answer), destination)
		}
	}()
}

func (h *AndroidVPN) dnsPolicy(runtime *androidRuntime, ctx context.Context, owner string, destination M.Socksaddr) func(string) bool {
	return func(domain string) bool {
		return h.choose(runtime, ctx, owner, domain, destination) != "reject"
	}
}
