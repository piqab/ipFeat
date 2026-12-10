package engine

import (
	"context"
	"net/netip"
	"sync"
)

type androidActiveFlow struct {
	owner       string
	destination netip.Addr
	cancel      context.CancelFunc
}

type androidActiveFlows struct {
	mu    sync.Mutex
	rules *androidRules
	open  map[*androidActiveFlow]struct{}
}

func (f *androidActiveFlows) track(parent context.Context, owner string, destination netip.Addr) (context.Context, func()) {
	ctx, cancel := context.WithCancel(parent)
	flow := &androidActiveFlow{owner: owner, destination: destination, cancel: cancel}
	f.mu.Lock()
	if f.rules == nil || f.rules.blocksActiveFlow(owner, destination) {
		cancel()
	} else {
		if f.open == nil {
			f.open = make(map[*androidActiveFlow]struct{})
		}
		f.open[flow] = struct{}{}
	}
	f.mu.Unlock()
	return ctx, func() {
		cancel()
		f.mu.Lock()
		delete(f.open, flow)
		f.mu.Unlock()
	}
}

func (f *androidActiveFlows) apply(rules *androidRules) {
	f.mu.Lock()
	defer f.mu.Unlock()
	defaultBlocked := rules != nil && rules.Default == "reject" && (f.rules == nil || f.rules.Default != "reject")
	f.rules = rules
	for flow := range f.open {
		if rules == nil || rules.blocksActiveFlow(flow.owner, flow.destination) ||
			defaultBlocked && flow.owner == "" && rules.IPs[flow.destination.String()] == "" {
			flow.cancel()
			delete(f.open, flow)
		}
	}
}
