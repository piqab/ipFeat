package engine

import (
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	N "github.com/sagernet/sing/common/network"
)

const androidLogCapacity = 2048

type AndroidConnectionEvent struct {
	At          int64  `json:"at"`
	ID          uint64 `json:"id,omitempty"`
	App         string `json:"app,omitempty"`
	Protocol    string `json:"protocol,omitempty"`
	Destination string `json:"destination,omitempty"`
	Configured  string `json:"configured,omitempty"`
	Route       string `json:"route,omitempty"`
	Reason      string `json:"reason,omitempty"`
	Status      string `json:"status"`
	Error       string `json:"error,omitempty"`
	Down        int64  `json:"down,omitempty"`
	Up          int64  `json:"up,omitempty"`
	Dropped     uint64 `json:"dropped,omitempty"`
}

type androidConnectionLog struct {
	enabled atomic.Bool
	mu      sync.Mutex
	next    atomic.Uint64
	events  []AndroidConnectionEvent
	dropped uint64
}

func (l *androidConnectionLog) setEnabled(enabled bool) {
	l.mu.Lock()
	l.enabled.Store(enabled)
	l.mu.Unlock()
}

func (l *androidConnectionLog) drain() []AndroidConnectionEvent {
	l.mu.Lock()
	defer l.mu.Unlock()
	events := l.events
	l.events = nil
	if l.dropped != 0 {
		events = append(events, AndroidConnectionEvent{
			At: time.Now().UnixMilli(), Status: "dropped", Dropped: l.dropped,
		})
		l.dropped = 0
	}
	return events
}

func (l *androidConnectionLog) add(event AndroidConnectionEvent) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.enabled.Load() {
		return
	}
	if len(l.events) == androidLogCapacity {
		l.dropped++
		return
	}
	event.At = time.Now().UnixMilli()
	l.events = append(l.events, event)
}

type androidTrace struct {
	log      *androidConnectionLog
	event    AndroidConnectionEvent
	down, up atomic.Int64
	terminal string
}

func (l *androidConnectionLog) begin(owner, protocol, destination, configured string) *androidTrace {
	if !l.enabled.Load() {
		return nil
	}
	trace := &androidTrace{
		log: l,
		event: AndroidConnectionEvent{
			ID: l.next.Add(1), App: owner, Protocol: protocol,
			Destination: destination, Configured: configured,
		},
	}
	trace.emit("started", nil, false)
	return trace
}

func (r *androidRules) configuredRoute(owner string, destination netip.AddrPort) string {
	app := r.Apps[owner]
	if app.Route != "" {
		return app.Route
	}
	if route := r.Groups[app.Group]; route != "" {
		return route
	}
	if route := r.ipRoute(destination); route != "" {
		return route
	}
	if owner == "" {
		return r.Default
	}
	return ""
}

func (t *androidTrace) route(decision androidRouteDecision, status string) {
	if t == nil {
		return
	}
	if status == "blocked" {
		t.terminal = status
	} else {
		t.terminal = ""
	}
	if t.event.Route == decision.route && t.event.Reason == decision.reason && t.event.Status == status {
		return
	}
	t.event.Route, t.event.Reason = decision.route, decision.reason
	t.event.Status = status
	t.emit(status, nil, false)
}

func (t *androidTrace) counts(receive bool) []N.CountFunc {
	if t == nil {
		return nil
	}
	if receive {
		return []N.CountFunc{func(n int64) { t.down.Add(n) }}
	}
	return []N.CountFunc{func(n int64) { t.up.Add(n) }}
}

func (t *androidTrace) end(err error, cancelled bool) {
	if t == nil || t.terminal != "" {
		return
	}
	switch {
	case cancelled:
		t.emit("cancelled", nil, true)
	case err != nil:
		t.emit("failed", err, true)
	default:
		t.emit("closed", nil, true)
	}
}

func (t *androidTrace) emit(status string, err error, totals bool) {
	event := t.event
	event.Status = status
	if err != nil {
		message := err.Error()
		if len(message) > 384 {
			message = message[:384]
		}
		event.Error = message
	}
	if totals {
		event.Down, event.Up = t.down.Load(), t.up.Load()
	}
	t.log.add(event)
}
