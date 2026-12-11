package engine

import (
	"errors"
	"testing"
)

func TestAndroidConnectionLogCapturesRoutesAndCanStop(t *testing.T) {
	var log androidConnectionLog
	if got := log.begin("tapo", "TCP", "192.168.11.130:443", "gateway"); got != nil {
		t.Fatal("disabled log allocated a trace")
	}
	log.setEnabled(true)
	trace := log.begin("tapo", "TCP", "192.168.11.130:443", "gateway")
	trace.route(androidRouteDecision{"direct", "local"}, "connected")
	trace.down.Add(76)
	trace.up.Add(21)
	trace.end(errors.New("socket failure"), false)

	log.setEnabled(false)
	trace.end(nil, false)
	events := log.drain()
	if len(events) != 3 {
		t.Fatalf("expected start, route and failure; got %+v", events)
	}
	if first, route, end := events[0], events[1], events[2]; first.Status != "started" ||
		route.Configured != "gateway" || route.Route != "direct" || route.Reason != "local" ||
		end.Status != "failed" || end.Down != 76 || end.Up != 21 || end.ID != first.ID {
		t.Fatalf("incorrect connection trace: %+v", events)
	}
}

func TestAndroidConnectionLogReportsDroppedEvents(t *testing.T) {
	var log androidConnectionLog
	log.setEnabled(true)
	for i := 0; i < androidLogCapacity+2; i++ {
		log.add(AndroidConnectionEvent{Status: "started"})
	}
	events := log.drain()
	if len(events) != androidLogCapacity+1 || events[len(events)-1].Dropped != 2 {
		t.Fatalf("unexpected overflow result: rows=%d", len(events))
	}
	if got := log.drain(); len(got) != 0 {
		t.Fatalf("expected empty log after draining, got %+v", got)
	}
}
