package engine

import (
	"net/netip"
	"testing"
)

func TestAndroidRouteSelection(t *testing.T) {
	internet := netip.MustParseAddrPort("203.0.113.7:443")
	local := netip.MustParseAddrPort("192.168.1.7:443")
	dns := netip.MustParseAddrPort("172.19.0.2:53")
	for _, tc := range []struct {
		name        string
		identity    string
		app         androidAppRule
		destination netip.AddrPort
		fallback    string
		domain      string
		answer      string
		every       bool
		askUnknown  bool
		want        string
		wantPrompt  bool
	}{
		{name: "known external without a route", identity: "app", destination: internet, fallback: "direct", want: "reject"},
		{name: "known local without a route", identity: "app", destination: local, fallback: "direct", want: "reject"},
		{name: "known app waits for choice", identity: "app", destination: internet, fallback: "gateway", askUnknown: true, want: "reject", wantPrompt: true},
		{name: "chosen once", identity: "app", destination: internet, askUnknown: true, answer: "gateway", want: "gateway", wantPrompt: true},
		{name: "manual domain blocks matching app without a personal route", identity: "app", destination: internet, domain: "reject", askUnknown: true, want: "reject"},
		{name: "personal before domain", identity: "app", app: androidAppRule{Route: "gateway"}, destination: internet, domain: "direct", want: "gateway"},
		{name: "blocked personal with local permission", identity: "app", app: androidAppRule{Route: "reject", Local: true}, destination: local, want: "reject"},
		{name: "explicit local permission", identity: "app", app: androidAppRule{Local: true}, destination: local, want: "direct"},
		{name: "local permission is separate from internet route", identity: "app", app: androidAppRule{Route: "gateway", Local: true}, destination: local, want: "direct"},
		{name: "missing personal route has no fallback", identity: "app", app: androidAppRule{Route: "removed"}, destination: internet, domain: "direct", want: "reject"},
		{name: "unattributed defaults even with domain rule", destination: internet, fallback: "gateway", domain: "direct", want: "gateway"},
		{name: "unattributed local defaults", destination: local, fallback: "gateway", want: "gateway"},
		{name: "unattributed missing default", destination: internet, fallback: "removed", want: "reject"},
		{name: "unattributed empty default", destination: internet, want: "reject"},
		{name: "unanswered repeated prompt blocks", identity: "app", app: androidAppRule{Route: "gateway"}, destination: internet, every: true, want: "reject", wantPrompt: true},
		{name: "apply configured choice", identity: "app", app: androidAppRule{Route: "gateway"}, destination: internet, every: true, answer: "configured", want: "gateway", wantPrompt: true},
		{name: "DNS can use a domain rule", identity: "app", destination: dns, domain: "gateway", want: "gateway"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rules := androidRules{
				available: map[string]bool{"direct": true, "reject": true, "gateway": true},
				Default:   tc.fallback, Every: tc.every, Unknown: tc.askUnknown,
			}
			if tc.app != (androidAppRule{}) {
				rules.Apps = map[string]androidAppRule{"app": tc.app}
			}
			prompted := false
			got := rules.choose(tc.identity, tc.destination, func() string { return tc.domain }, func(bool) string {
				prompted = true
				return tc.answer
			})
			if got.route != tc.want || prompted != tc.wantPrompt {
				t.Fatalf("got route %q, prompted %v; want %q, prompted %v", got.route, prompted, tc.want, tc.wantPrompt)
			}
		})
	}
}

func TestAndroidServiceDNSLeavesNewAppPromptAndAppBlockIntact(t *testing.T) {
	// A different configured address must work without changing the policy implementation.
	dns := netip.MustParseAddrPort("172.19.0.6:53")
	oldDNS := netip.MustParseAddrPort("172.19.0.2:53")
	rules := androidRules{
		serviceDNS: dns,
		available:  map[string]bool{"direct": true, "reject": true},
		Default:    "reject",
		Unknown:    true,
		IPs:        map[string]string{dns.Addr().String(): "reject", oldDNS.Addr().String(): "reject"},
		Apps:       map[string]androidAppRule{"blocked": {Route: "reject"}},
	}
	domain := func() string { return "" }
	ask := func(every bool) string {
		if every {
			t.Fatal("expected a first-time app request")
		}
		return "direct"
	}
	if rules.blocksActiveFlow("opera", dns) {
		t.Fatal("the service DNS IP rule blocked the flow before the prompt")
	}
	if decision := rules.choose("opera", dns, domain, ask); decision != (androidRouteDecision{"direct", "request"}) {
		t.Fatalf("new app must reach the normal route prompt, got %+v", decision)
	}

	noPrompt := func(bool) string {
		t.Fatal("blocked or unattributed flow unexpectedly asked")
		return ""
	}
	for _, tc := range []struct {
		app string
		dst netip.AddrPort
		why string
	}{
		{"blocked", dns, "app"},
		{"opera", oldDNS, "ip"},
		{"opera", netip.AddrPortFrom(dns.Addr(), 443), "ip"},
		{"", dns, "default"},
	} {
		if decision := rules.choose(tc.app, tc.dst, domain, noPrompt); decision != (androidRouteDecision{"reject", tc.why}) {
			t.Errorf("%q %s: got %+v, want reject (%s)", tc.app, tc.dst, decision, tc.why)
		}
	}
}
