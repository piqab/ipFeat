package engine

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"slices"
	"sync"
	"time"

	shadowsocks "github.com/sagernet/sing-shadowsocks2"
	"github.com/sagernet/sing/common/buf"
	"github.com/sagernet/sing/common/bufio"
	M "github.com/sagernet/sing/common/metadata"
	"github.com/sagernet/sing/common/varbin"
	"github.com/sagernet/sing/protocol/socks/socks5"
)

type Proxy struct {
	policy          *Policy
	profile         Profile
	outbounds       map[string]Outbound
	methods         map[string]shadowsocks.Method
	transports      systemTransports
	transportRoutes map[string]bool
	systemRoutes    map[string]bool
	rejectedRoutes  map[string]error
	systemDefault   string
	OnRoute         func(Decision)
}

func NewProxy(ctx context.Context, policy *Policy, profile Profile) (*Proxy, error) {
	if policy == nil {
		return nil, errors.New("routing policy is required")
	}
	if err := profile.Validate(); err != nil {
		return nil, err
	}
	proxy := &Proxy{policy: policy, profile: profile, outbounds: map[string]Outbound{}, methods: map[string]shadowsocks.Method{}}
	for _, outbound := range profile.Outbound {
		proxy.outbounds[outbound.Tag] = outbound
		if outbound.Type != "shadowsocks" {
			continue
		}
		method, err := shadowsocks.CreateMethod(ctx, outbound.Method, shadowsocks.MethodOptions{Password: outbound.Password})
		if err != nil {
			return nil, fmt.Errorf("invalid Shadowsocks settings for outbound %q", outbound.Tag)
		}
		proxy.methods[outbound.Tag] = method
	}
	return proxy, nil
}

// Serve accepts TCP CONNECT requests on a loopback SOCKS5 listener.
func (p *Proxy) Serve(ctx context.Context, listener net.Listener) error {
	address, ok := listener.Addr().(*net.TCPAddr)
	if !ok || !address.IP.IsLoopback() {
		return errors.New("SOCKS5 listener must bind to loopback")
	}
	ctx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(ctx, func() { listener.Close() })
	var active sync.WaitGroup
	defer func() {
		cancel()
		stop()
		listener.Close()
		active.Wait()
	}()
	slots := make(chan struct{}, 256)
	for {
		conn, err := listener.Accept()
		if err != nil {
			if ctx.Err() == nil && !errors.Is(err, net.ErrClosed) {
				return err
			}
			return nil
		}
		select {
		case slots <- struct{}{}:
		default:
			conn.Close()
			continue
		}
		active.Add(1)
		go func() {
			defer active.Done()
			defer func() { <-slots }()
			p.handle(ctx, conn)
		}()
	}
}

func (p *Proxy) handle(ctx context.Context, conn net.Conn) {
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	conn.SetDeadline(time.Now().Add(15 * time.Second))
	reader := varbin.StubReader(conn)
	greeting, err := socks5.ReadAuthRequest(reader)
	if err != nil {
		return
	}
	if !slices.Contains(greeting.Methods, socks5.AuthTypeNotRequired) {
		socks5.WriteAuthResponse(conn, socks5.AuthResponse{Method: 255})
		return
	}
	if socks5.WriteAuthResponse(conn, socks5.AuthResponse{Method: socks5.AuthTypeNotRequired}) != nil {
		return
	}
	request, err := socks5.ReadRequest(reader)
	if err != nil {
		return
	}
	if request.Command != socks5.CommandConnect {
		p.reply(conn, socks5.ReplyCodeUnsupported)
		return
	}
	dest := request.Destination.Unwrap()
	if dest.Port == 0 || (!dest.IsIP() && !validDomain(domainKey(dest.Fqdn))) {
		p.reply(conn, socks5.ReplyCodeAddressTypeUnsupported)
		return
	}
	dialContext, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	decision, err := p.policy.Route(dialContext, Flow{
		IP: dest.Addr, Domain: dest.Fqdn, Port: dest.Port,
	}, p.profile.Default)
	if err != nil {
		p.reply(conn, socks5.ReplyCodeFailure)
		return
	}
	if p.profile.BlockIPv6 && dest.Addr.Is6() {
		decision = Decision{Route: "reject", Layer: Block}
	}
	if p.OnRoute != nil {
		p.OnRoute(decision)
	}
	if decision.Route == "reject" {
		p.reply(conn, socks5.ReplyCodeNotAllowed)
		return
	}
	if decision.Target.IsValid() {
		dest = M.SocksaddrFromNetIP(decision.Target)
	}
	remote, err := p.dial(dialContext, decision.Route, dest)
	if err != nil {
		p.reply(conn, socks5.ReplyCodeHostUnreachable)
		return
	}
	defer remote.Close()
	if err := socks5.WriteResponse(conn, socks5.Response{ReplyCode: socks5.ReplyCodeSuccess}); err != nil {
		return
	}
	conn.SetDeadline(time.Time{})
	_ = bufio.CopyConn(ctx, conn, remote)
}

func (p *Proxy) reply(conn net.Conn, code byte) {
	_ = socks5.WriteResponse(conn, socks5.Response{ReplyCode: code})
}

func (p *Proxy) dial(ctx context.Context, tag string, destination M.Socksaddr) (net.Conn, error) {
	return p.dialNetwork(ctx, &net.Dialer{}, "tcp", tag, destination)
}

func (p *Proxy) dialNetwork(ctx context.Context, dialer *net.Dialer, network, tag string, destination M.Socksaddr) (net.Conn, error) {
	if p.transportRoutes[tag] {
		return p.transports.dial(ctx, network, tag, destination)
	}
	if p.profile.BlockIPv6 {
		network += "4"
	}
	outbound, found := p.outbounds[tag]
	if tag == "direct" || outbound.Type == "direct" {
		return dialer.DialContext(ctx, network, destination.String())
	}
	method := p.methods[tag]
	if !found || method == nil {
		return nil, errors.New("outbound is unavailable")
	}
	server, err := dialer.DialContext(ctx, network, outbound.address())
	if err != nil {
		return nil, err
	}
	if network == "udp" || network == "udp4" {
		packets := method.DialPacketConn(server)
		return &boundDatagramConn{BindPacketConn: bufio.NewBindPacketConn(packets, destination)}, nil
	}
	return method.DialEarlyConn(server, destination), nil
}

type boundDatagramConn struct {
	bufio.BindPacketConn
}

func (c *boundDatagramConn) Read(data []byte) (int, error) {
	// The receive buffer must accommodate the encrypted datagram and its headers,
	// even when the caller has room for only the plaintext.
	packet := buf.NewSize(65536)
	defer packet.Release()
	if _, err := c.ReadPacket(packet); err != nil {
		return 0, err
	}
	if packet.Len() > len(data) {
		return 0, io.ErrShortBuffer
	}
	return copy(data, packet.Bytes()), nil
}
