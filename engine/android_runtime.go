package engine

import (
	"sync"
	"sync/atomic"
	"time"
)

type androidRuntime struct {
	transports systemTransports
	domains    []systemMatch
	rules      atomic.Pointer[androidRules]
	users      int // guarded by androidRuntimeStore.mu
	retired    bool
	expires    int64
}

func (r *androidRuntime) advanced() bool {
	return r.expires > time.Now().Unix()
}

type androidRuntimeStore struct {
	mu      sync.Mutex
	current *androidRuntime
}

func (s *androidRuntimeStore) acquire() *androidRuntime {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.current != nil {
		s.current.users++
	}
	return s.current
}

func (s *androidRuntimeStore) release(runtime *androidRuntime) {
	s.mu.Lock()
	runtime.users--
	closeTransport := runtime.retired && runtime.users == 0
	s.mu.Unlock()
	if closeTransport {
		runtime.transports.close()
	}
}

func (s *androidRuntimeStore) swap(next *androidRuntime) {
	s.mu.Lock()
	previous := s.current
	s.current = next
	closeTransport := false
	if previous != nil {
		previous.retired = true
		closeTransport = previous.users == 0
	}
	s.mu.Unlock()
	if closeTransport {
		previous.transports.close()
	}
}
