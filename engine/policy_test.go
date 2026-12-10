package engine

import (
	"context"
	"fmt"
	"net/netip"
	"path/filepath"
	"testing"
)

func TestPolicyPrecedenceAndDelta(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "policy.db")
	policy, err := OpenPolicy(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer policy.Close()
	routes := map[string]bool{"direct": true, "proxy": true}
	rules := []Rule{
		{ID: "block", Layer: Block, Kind: "ip", Match: "192.0.2.1", Route: "reject"},
		{ID: "redirect", Layer: Redirect, Kind: "domain", Match: "test.example", Owner: "/browser", Port: 443, Route: "direct", Target: netip.MustParseAddrPort("192.168.10.1:8443")},
		{ID: "domain", Layer: Domain, Kind: "domain", Match: "*.example", Route: "proxy"},
		{ID: "ip", Layer: PersonalIP, Kind: "ip", Match: "192.0.2.2", Route: "proxy"},
		{ID: "app", Layer: Application, Kind: "process", Match: "/browser", Route: "direct"},
	}
	if err := policy.Apply(ctx, PolicyUpdate{Upsert: rules}, routes); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		ip, domain, process, expected string
	}{
		{"192.0.2.1", "test.example", "/browser", "block"},
		{"192.0.2.2", "test.example", "/browser", "redirect"},
		{"192.0.2.2", "test.example", "/other", "domain"},
		{"192.0.2.2", "different.test", "/browser", "ip"},
		{"192.168.10.1", "test.example", "/other", ""},
		{"192.0.2.2", "example", "/browser", "ip"},
	} {
		got, err := policy.Route(ctx, Flow{IP: netip.MustParseAddr(tc.ip), Domain: tc.domain, Process: tc.process, Port: 443}, "direct")
		if err != nil || got.RuleID != tc.expected {
			t.Fatalf("expected %q, got %+v, %v", tc.expected, got, err)
		}
		if tc.expected == "redirect" && got.Target != rules[1].Target {
			t.Fatalf("redirect destination mismatch: %s", got.Target)
		}
	}
	if err := policy.Apply(ctx, PolicyUpdate{Remove: []string{"ip"}, Upsert: []Rule{
		{ID: "bad", Layer: Domain, Kind: "domain", Match: "test.example", Route: "missing"},
	}}, routes); err == nil {
		t.Fatal("policy accepted an unknown outbound")
	}
	flow := Flow{Process: "/browser", IP: netip.MustParseAddr("192.0.2.2")}
	got, err := policy.Route(ctx, flow, "direct")
	if err != nil || got.RuleID != "ip" {
		t.Fatalf("failed update committed a removal: %+v, %v", got, err)
	}
	if err := policy.Apply(ctx, PolicyUpdate{
		Order: []Layer{Application, PersonalIP, Commands, IPGroup, AppGroup},
	}, routes); err != nil {
		t.Fatal(err)
	}
	second, err := OpenPolicy(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer second.Close()
	got, err = second.Route(ctx, flow, "direct")
	if err != nil || got.RuleID != "app" {
		t.Fatalf("changed priority did not persist: %+v, %v", got, err)
	}
}

func TestPolicyAboveFormerDocumentLimit(t *testing.T) {
	ctx := context.Background()
	policy, err := OpenPolicy(ctx, ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer policy.Close()
	routes := map[string]bool{"direct": true}
	update := PolicyUpdate{}
	for i := range 22000 {
		id := fmt.Sprintf("host-%05d", i)
		update.Upsert = append(update.Upsert, Rule{ID: id, Layer: Domain, Kind: "domain", Match: id + ".example.test", Route: "direct"})
	}
	if err := policy.Apply(ctx, update, routes); err != nil {
		t.Fatal(err)
	}
	if err := policy.Apply(ctx, PolicyUpdate{Remove: []string{"host-21998"}}, routes); err != nil {
		t.Fatal(err)
	}
	got, err := policy.Route(ctx, Flow{Domain: "HOST-21999.EXAMPLE.TEST."}, "reject")
	if err != nil || got.RuleID != "host-21999" {
		t.Fatalf("large policy lookup failed: %+v, %v", got, err)
	}
	got, err = policy.Route(ctx, Flow{Domain: "host-21998.example.test"}, "reject")
	if err != nil || got.RuleID != "" || got.Route != "reject" {
		t.Fatalf("delta removal failed: %+v, %v", got, err)
	}
}
