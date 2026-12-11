package engine

import "testing"

type observedAndroidTransports struct {
	systemTransports
	closed int
}

func (t *observedAndroidTransports) close() { t.closed++ }

func TestAndroidRuntimeKeepsInFlightTransportsDuringReload(t *testing.T) {
	var store androidRuntimeStore
	old := &observedAndroidTransports{}
	fresh := &observedAndroidTransports{}
	first := &androidRuntime{transports: old}
	second := &androidRuntime{transports: fresh}
	store.swap(first)
	activeFlow := store.acquire()
	waitingFlow := store.acquire()

	store.swap(second)
	if selected := store.acquire(); selected != second {
		t.Fatalf("new connection got runtime %p, want %p", selected, second)
	} else {
		store.release(selected)
	}
	if activeFlow != first || waitingFlow != first || old.closed != 0 {
		t.Fatal("reload interrupted an old connection")
	}
	store.release(activeFlow)
	if old.closed != 0 {
		t.Fatal("reload closed shared transports before the last old connection finished")
	}
	store.release(waitingFlow)
	store.swap(nil)
	if old.closed != 1 || fresh.closed != 1 || store.acquire() != nil {
		t.Fatal("each transport set should close exactly once when unused")
	}
}
