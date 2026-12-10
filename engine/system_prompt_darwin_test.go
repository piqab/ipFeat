//go:build darwin && !ios

package engine

import (
	"net/netip"
	"testing"
)

func TestUnattributedPromptRequiresItsOwnSetting(t *testing.T) {
	policy := systemPolicy{Socket: "prompt.sock", AskEvery: true}
	flow := managedFlow{destination: netip.MustParseAddrPort("192.0.2.10:443"), network: "tcp"}
	if request, key := policy.promptFor(flow, nil); key != "" {
		t.Fatalf("unattributed request bypassed its own setting: %s", request.Kind)
	}

	policy.AskUnattributed = true
	if request, key := policy.promptFor(flow, nil); key == "" || request.Kind != "every_unattributed" {
		t.Fatalf("enabled unattributed request was lost: %s", request.Kind)
	}

	policy.AskUnattributed = false
	flow.owner = processOwner{path: "/usr/bin/ssh", pid: 42}
	if request, key := policy.promptFor(flow, nil); key == "" || request.Kind != "every" {
		t.Fatalf("identified process was affected by the unattributed setting: %s", request.Kind)
	}
}
