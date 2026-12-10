package engine

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/miekg/dns"
	M "github.com/sagernet/sing/common/metadata"
)

type tunnelDNS struct {
	connect func(context.Context, string, M.Socksaddr) (net.Conn, error)
	server  M.Socksaddr
	names   map[netip.Addr]dnsName
	lock    sync.Mutex
}

type dnsName struct {
	value string
	until time.Time
}

func (d *tunnelDNS) exchange(ctx context.Context, query *dns.Msg, network string, server M.Socksaddr) *dns.Msg {
	if query.Response || query.Opcode != dns.OpcodeQuery || len(query.Question) != 1 {
		return new(dns.Msg).SetRcode(query, dns.RcodeServerFailure)
	}
	if query.Question[0].Qtype == dns.TypeAAAA {
		return new(dns.Msg).SetReply(query)
	}
	answer, err := d.exchangeTransport(ctx, query, network, server)
	// Both requests use the same resolver and routing decision. A silent UDP
	// path must not prevent DNS from using TCP through the selected outbound.
	if network == "udp" && (err != nil || answer.Truncated) {
		if tcp, tcpErr := d.exchangeTransport(ctx, query, "tcp", server); tcpErr == nil {
			answer, err = tcp, nil
		}
	} else if network == "tcp" && errors.Is(err, errUnsupportedNetwork) {
		answer, err = d.exchangeTransport(ctx, query, "udp", server)
	}
	if err != nil {
		return new(dns.Msg).SetRcode(query, dns.RcodeServerFailure)
	}
	if !answer.Truncated && answer.Rcode == dns.RcodeSuccess && query.Question[0].Qtype == dns.TypeA {
		d.remember(query.Question[0].Name, answer.Answer)
	}
	return answer
}

func (d *tunnelDNS) exchangeTransport(ctx context.Context, query *dns.Msg, network string, server M.Socksaddr) (*dns.Msg, error) {
	timeout := 3 * time.Second
	if network == "udp" {
		timeout = 2 * time.Second
	}
	attempt, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	conn, err := d.connect(attempt, network, server)
	if err != nil {
		return nil, fmt.Errorf("%s connect: %w", network, err)
	}
	defer conn.Close()
	stop := context.AfterFunc(attempt, func() { conn.Close() })
	defer stop()
	answer, _, err := (&dns.Client{Timeout: timeout, UDPSize: 1232}).ExchangeWithConnContext(attempt, query, &dns.Conn{Conn: conn})
	if err != nil {
		return nil, fmt.Errorf("%s exchange: %w", network, err)
	}
	if answer == nil || !answer.Response || len(answer.Question) != 1 ||
		!strings.EqualFold(answer.Question[0].Name, query.Question[0].Name) ||
		answer.Question[0].Qtype != query.Question[0].Qtype || answer.Question[0].Qclass != query.Question[0].Qclass {
		return nil, fmt.Errorf("%s returned an invalid DNS response", network)
	}
	return answer, nil
}

func (d *tunnelDNS) checkResolver(ctx context.Context) error {
	query := new(dns.Msg).SetQuestion("invalid.", dns.TypeA)
	var failures []error
	for _, network := range []string{"udp", "tcp"} {
		answer, err := d.exchangeTransport(ctx, query, network, d.server)
		if err == nil && !answer.Truncated && (answer.Rcode == dns.RcodeSuccess || answer.Rcode == dns.RcodeNameError) {
			return nil
		}
		if err == nil {
			err = fmt.Errorf("%s response %s (truncated: %t)", network, dns.RcodeToString[answer.Rcode], answer.Truncated)
		}
		failures = append(failures, err)
	}
	return fmt.Errorf("resolver %s: %w", d.server, errors.Join(failures...))
}

func (d *tunnelDNS) replyPacket(ctx context.Context, data []byte, server M.Socksaddr) []byte {
	return d.replyPacketWithPolicy(ctx, data, server, nil)
}

func (d *tunnelDNS) replyPacketWithPolicy(ctx context.Context, data []byte, server M.Socksaddr, allowed func(string) bool) []byte {
	var query dns.Msg
	if query.Unpack(data) != nil || query.Response {
		return nil
	}
	answer := d.exchangeWithPolicy(ctx, &query, "udp", server, allowed)
	size := dns.MinMsgSize
	if opt := query.IsEdns0(); opt != nil {
		size = min(1232, max(size, int(opt.UDPSize())))
	}
	answer.Truncate(size)
	wire, err := answer.Pack()
	if err != nil {
		return nil
	}
	return wire
}

func (d *tunnelDNS) serveTCP(ctx context.Context, conn net.Conn, server M.Socksaddr) error {
	return d.serveTCPWithPolicy(ctx, conn, server, nil)
}

func (d *tunnelDNS) serveTCPWithPolicy(ctx context.Context, conn net.Conn, server M.Socksaddr, allowed func(string) bool) error {
	dnsConn := &dns.Conn{Conn: conn}
	for {
		if err := conn.SetDeadline(time.Now().Add(15 * time.Second)); err != nil {
			return err
		}
		query, err := dnsConn.ReadMsg()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		answer := d.exchangeWithPolicy(ctx, query, "tcp", server, allowed)
		if err := dnsConn.WriteMsg(answer); err != nil {
			return err
		}
	}
}

func (d *tunnelDNS) exchangeWithPolicy(ctx context.Context, query *dns.Msg, network string, server M.Socksaddr, allowed func(string) bool) *dns.Msg {
	if allowed != nil && !query.Response && query.Opcode == dns.OpcodeQuery && len(query.Question) == 1 &&
		!allowed(domainKey(query.Question[0].Name)) {
		return new(dns.Msg).SetRcode(query, dns.RcodeRefused)
	}
	return d.exchange(ctx, query, network, server)
}

func (d *tunnelDNS) remember(name string, records []dns.RR) {
	name = domainKey(name)
	if !validDomain(name) {
		return
	}
	aliases := map[string]bool{name: true}
	for _, rr := range records {
		alias, ok := rr.(*dns.CNAME)
		if ok && aliases[domainKey(alias.Hdr.Name)] {
			aliases[domainKey(alias.Target)] = true
		}
	}
	now := time.Now()
	d.lock.Lock()
	defer d.lock.Unlock()
	for _, rr := range records {
		answer, ok := rr.(*dns.A)
		if !ok || !aliases[domainKey(answer.Hdr.Name)] || answer.Hdr.Ttl == 0 {
			continue
		}
		ip, ok := netip.AddrFromSlice(answer.A)
		if !ok {
			continue
		}
		ip = ip.Unmap()
		previous, present := d.names[ip]
		if !present && len(d.names) >= 8192 {
			for cachedIP, value := range d.names {
				if !value.until.After(now) {
					delete(d.names, cachedIP)
				}
			}
			if len(d.names) >= 8192 {
				continue
			}
		}
		ttl := min(time.Duration(answer.Hdr.Ttl)*time.Second, 10*time.Minute)
		entry := dnsName{value: name, until: now.Add(ttl)}
		if previous.until.After(now) && previous.value != name {
			// Shared IPs do not identify a unique hostname.
			entry.value = ""
			if previous.until.After(entry.until) {
				entry.until = previous.until
			}
		}
		d.names[ip] = entry
	}
}

func (d *tunnelDNS) name(ip netip.Addr) string {
	d.lock.Lock()
	defer d.lock.Unlock()
	ip = ip.Unmap()
	entry := d.names[ip]
	if !entry.until.After(time.Now()) {
		delete(d.names, ip)
		return ""
	}
	return entry.value
}
