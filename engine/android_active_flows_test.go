package engine

import (
	"context"
	"net"
	"net/netip"
	"testing"
	"time"
)

func TestAndroidBlockClosesAlreadyOpenAppFlow(t *testing.T) {
	var flows androidActiveFlows
	destination := netip.MustParseAddr("192.168.11.5")
	flows.apply(&androidRules{Apps: map[string]androidAppRule{"camera": {Route: "direct"}}})
	parent := context.Background()
	camera, release := flows.track(parent, "camera", destination)
	defer release()
	other, releaseOther := flows.track(parent, "other", destination)
	defer releaseOther()

	handler, app := net.Pipe()
	defer handler.Close()
	defer app.Close()
	defer context.AfterFunc(camera, func() { _ = handler.Close() })()

	flows.apply(&androidRules{Apps: map[string]androidAppRule{"camera": {Route: "reject", Local: true}}})
	if camera.Err() == nil || other.Err() != nil {
		t.Fatalf("camera=%v, other=%v", camera.Err(), other.Err())
	}
	if err := app.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := app.Read(make([]byte, 1)); err == nil || isTimeout(err) {
		t.Fatalf("camera's open connection should close immediately, got %v", err)
	}
	again, releaseAgain := flows.track(parent, "camera", destination)
	defer releaseAgain()
	if again.Err() == nil {
		t.Fatal("a concurrent or subsequent camera flow must see the same block")
	}
}

func TestAndroidDefaultBlockLeavesSavedIPAndNewUnknownPromptAvailable(t *testing.T) {
	var flows androidActiveFlows
	parent := context.Background()
	address := netip.MustParseAddr("192.0.2.1")
	saved := netip.MustParseAddr("192.0.2.2")
	flows.apply(&androidRules{Default: "direct"})
	unknown, release := flows.track(parent, "", address)
	defer release()
	allowed, releaseAllowed := flows.track(parent, "", saved)
	defer releaseAllowed()

	flows.apply(&androidRules{Default: "reject", IPs: map[string]string{saved.String(): "direct"}})
	if unknown.Err() == nil || allowed.Err() != nil {
		t.Fatalf("unknown=%v, saved IP=%v", unknown.Err(), allowed.Err())
	}
	newUnknown, releaseNew := flows.track(parent, "", address)
	defer releaseNew()
	if newUnknown.Err() != nil {
		t.Fatal("the routing decision must still be able to show an enabled unknown-connection prompt")
	}
}

func isTimeout(err error) bool {
	e, ok := err.(net.Error)
	return ok && e.Timeout()
}
