package engine

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/netip"
	"os"
)

type TunnelConfig struct {
	Profile      Profile           `json:"profile"`
	Outbounds    []json.RawMessage `json:"outbounds,omitempty"`
	DefaultRoute string            `json:"default_route,omitempty"`
	DNS          netip.AddrPort    `json:"dns"`
	DNSDirect    bool              `json:"dns_direct,omitempty"`
	PromptSocket string            `json:"prompt_socket,omitempty"`
	PolicyPath   string            `json:"-"`
	PolicyAck    string            `json:"-"`
}

func ReadTunnelConfig(source io.Reader) (TunnelConfig, error) {
	var options TunnelConfig
	decoder := json.NewDecoder(source)
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&options); err != nil {
		return options, errors.New("invalid ipFeat system engine configuration")
	}
	var trailing json.RawMessage
	if err := decoder.Decode(&trailing); err != io.EOF {
		return options, errors.New("unexpected data after system engine configuration")
	}
	address := options.DNS.Addr()
	if !address.Is4() || !address.IsGlobalUnicast() || options.DNS.Port() == 0 || captureIPv4.Contains(address) {
		return options, errors.New("a usable IPv4 DNS server is required")
	}
	if !options.Profile.BlockIPv6 || options.defaultOutbound() == "reject" {
		return options, errors.New("the system engine currently requires an IPv4 default outbound")
	}
	for _, outbound := range options.Profile.Outbound {
		if outbound.Type == "direct" {
			continue
		}
		ip, err := netip.ParseAddr(outbound.Server)
		if err != nil || !ip.Is4() || captureIPv4.Contains(ip) {
			return options, errors.New("system outbounds currently require a literal IPv4 server address")
		}
	}
	return options, options.Profile.Validate()
}

func PrepareTunnel(ctx context.Context, config TunnelConfig) (*Proxy, func(), error) {
	routes := config.Profile.Routes()
	var transports systemTransports
	var transportRoutes map[string]bool
	var rejected map[string]error
	if len(config.Outbounds) != 0 {
		var err error
		transports, err = newSystemTransports(ctx, config.Outbounds)
		if err != nil {
			return nil, nil, err
		}
		transportRoutes = transports.routes()
		for tag := range transportRoutes {
			routes[tag] = true
		}
		rejected = transports.errors()
	}
	var policy *Policy
	cleanup := func() {
		if transports != nil {
			transports.close()
		}
		if policy != nil {
			_ = policy.Close()
		}
	}
	if err := validateSystemRoute(config.defaultOutbound(), routes, rejected); err != nil {
		cleanup()
		return nil, nil, err
	}
	if config.PolicyPath != "" {
		data, err := os.ReadFile(config.PolicyPath)
		if err != nil {
			cleanup()
			return nil, nil, err
		}
		live, err := readSystemPolicy(data, routes, rejected)
		if err != nil {
			cleanup()
			return nil, nil, err
		}
		if config.PromptSocket != live.Socket {
			cleanup()
			return nil, nil, errors.New("prompt socket changed in the system policy")
		}
	}
	var err error
	policy, err = OpenPolicy(ctx, ":memory:")
	if err != nil {
		cleanup()
		return nil, nil, err
	}
	if err := policy.Apply(ctx, PolicyUpdate{Upsert: config.Profile.Rules, Order: config.Profile.Priority}, routes); err != nil {
		cleanup()
		return nil, nil, err
	}
	proxy, err := NewProxy(ctx, policy, config.Profile)
	if err != nil {
		cleanup()
		return nil, nil, err
	}
	proxy.transports = transports
	proxy.transportRoutes = transportRoutes
	proxy.systemRoutes = routes
	proxy.rejectedRoutes = rejected
	proxy.systemDefault = config.defaultOutbound()
	return proxy, cleanup, nil
}

func (config TunnelConfig) defaultOutbound() string {
	if config.DefaultRoute != "" {
		return config.DefaultRoute
	}
	return config.Profile.Default
}

var captureIPv4 = netip.MustParsePrefix("172.19.0.1/30")
