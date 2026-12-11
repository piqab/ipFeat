package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/inbound"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/protocol/anytls"
	"github.com/sagernet/sing-box/protocol/hysteria2"
	"github.com/sagernet/sing-box/protocol/shadowsocks"
	"github.com/sagernet/sing-box/protocol/trojan"
	"github.com/sagernet/sing-box/protocol/vless"
	"github.com/sagernet/sing-box/protocol/vmess"
	"github.com/sagernet/sing/common/bufio"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
	"github.com/sagernet/sing/service/pause"
)

func Open(ctx context.Context, data []byte, check bool) (io.Closer, error) {
	var config Config
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&config); err != nil {
		return nil, err
	}
	if err := dec.Decode(new(json.RawMessage)); err != io.EOF || config.Version != Version {
		return nil, errors.New("Invalid ipFeat server configuration version")
	}
	var header struct {
		Type string `json:"type"`
		Tag  string `json:"tag"`
	}
	if err := json.Unmarshal(config.Inbound, &header); err != nil {
		return nil, err
	}
	registry := inbound.NewRegistry()
	shadowsocks.RegisterInbound(registry)
	vless.RegisterInbound(registry)
	vmess.RegisterInbound(registry)
	trojan.RegisterInbound(registry)
	hysteria2.RegisterInbound(registry)
	anytls.RegisterInbound(registry)
	options, ok := registry.CreateOptions(header.Type)
	if !ok || header.Tag != "server-in" {
		return nil, errors.New("Invalid ipFeat server protocol or tag")
	}
	dec = json.NewDecoder(bytes.NewReader(config.Inbound))
	var fields map[string]json.RawMessage
	if err := dec.Decode(&fields); err != nil {
		return nil, err
	}
	delete(fields, "type")
	delete(fields, "tag")
	content, err := json.Marshal(fields)
	if err != nil {
		return nil, err
	}
	dec = json.NewDecoder(bytes.NewReader(content))
	dec.DisallowUnknownFields()
	if err := dec.Decode(options); err != nil {
		return nil, err
	}

	ctx = pause.WithDefaultManager(service.ContextWithDefaultRegistry(ctx))
	logger := log.NewNOPFactory().Logger()
	scope := adapter.NewScope(ctx, logger)
	router := &directRouter{ctx: ctx, dialer: net.Dialer{Timeout: 12 * time.Second}}
	handler, err := registry.Create(scope.Context(), router, logger, header.Tag, header.Type, options)
	if err != nil {
		_ = scope.Close()
		return nil, err
	}
	if !check {
		for _, stage := range adapter.ListStartStages {
			if err := scope.Start(header.Tag, handler, stage); err != nil {
				_ = scope.Close()
				return nil, err
			}
		}
	}
	return scope, nil
}

// directRouter is the only forwarding path of the standalone server.
type directRouter struct {
	ctx    context.Context
	dialer net.Dialer
}

func (r *directRouter) RouteConnection(ctx context.Context, conn net.Conn, metadata adapter.InboundContext) error {
	defer conn.Close()
	stop := context.AfterFunc(r.ctx, func() { _ = conn.Close() })
	defer stop()
	out, err := r.dialer.DialContext(ctx, "tcp", metadata.Destination.String())
	if err != nil {
		_ = N.ReportHandshakeFailure(conn, err)
		return err
	}
	defer out.Close()
	if err := N.ReportConnHandshakeSuccess(conn, out); err != nil {
		return err
	}
	return bufio.CopyConn(ctx, conn, out)
}

func (r *directRouter) RoutePacketConnection(ctx context.Context, conn N.PacketConn, metadata adapter.InboundContext) error {
	defer conn.Close()
	stop := context.AfterFunc(r.ctx, func() { _ = conn.Close() })
	defer stop()
	out, err := r.dialer.DialContext(ctx, "udp", metadata.Destination.String())
	if err != nil {
		_ = N.ReportHandshakeFailure(conn, err)
		return err
	}
	defer out.Close()
	if err := N.ReportPacketConnHandshakeSuccess(conn, out.(*net.UDPConn)); err != nil {
		return err
	}
	return bufio.CopyPacketConn(ctx, conn, bufio.NewUnbindPacketConnWithAddr(out, metadata.Destination))
}

func (r *directRouter) RouteConnectionEx(ctx context.Context, conn net.Conn, metadata adapter.InboundContext, done N.CloseHandlerFunc) {
	err := r.RouteConnection(ctx, conn, metadata)
	if done != nil {
		done(err)
	}
}
func (r *directRouter) RoutePacketConnectionEx(ctx context.Context, conn N.PacketConn, metadata adapter.InboundContext, done N.CloseHandlerFunc) {
	err := r.RoutePacketConnection(ctx, conn, metadata)
	if done != nil {
		done(err)
	}
}
func (*directRouter) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (*directRouter) Close() error                                   { return nil }
func (*directRouter) PreMatch(adapter.InboundContext, []byte) adapter.PreMatchResult {
	return adapter.PreMatchResult{}
}
func (*directRouter) HijackDNSPacket(context.Context, []byte, N.PacketWriter, adapter.InboundContext) {
}
func (*directRouter) RuleSet(string) (adapter.RuleSet, bool)     { return nil, false }
func (*directRouter) Rules() []adapter.Rule                      { return nil }
func (*directRouter) NeedFindProcess() bool                      { return false }
func (*directRouter) NeedFindNeighbor() bool                     { return false }
func (*directRouter) NeighborResolver() adapter.NeighborResolver { return nil }
func (*directRouter) AppendTracker(adapter.ConnectionTracker)    {}
func (*directRouter) ResetNetwork()                              {}
