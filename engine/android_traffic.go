package engine

import (
	"context"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

type androidTrafficKey struct {
	App    string `json:"app"`
	Route  string `json:"route"`
	Reason string `json:"reason"`
}

type AndroidTrafficSample struct {
	androidTrafficKey
	DownBPS int64  `json:"down_bps"`
	UpBPS   int64  `json:"up_bps"`
	Status  string `json:"status"`
}

const androidTrafficWindowSize = 3

type androidTrafficBytes struct {
	down, up int64
}

type AndroidTopTraffic struct {
	App     string `json:"app"`
	DownBPS int64  `json:"down_bps"`
	UpBPS   int64  `json:"up_bps"`
}

type androidTrafficCounter struct {
	down, up        atomic.Int64
	downBPS, upBPS  int64
	active, dialing int
	failure         bool
	lastChange      time.Time
	recent          [androidTrafficWindowSize]androidTrafficBytes
}

type androidTraffic struct {
	mu         sync.Mutex
	entries    map[androidTrafficKey]*androidTrafficCounter
	window     [androidTrafficWindowSize]time.Duration
	nextSample int
}

func (t *androidTraffic) entry(key androidTrafficKey) *androidTrafficCounter {
	if t.entries == nil {
		t.entries = make(map[androidTrafficKey]*androidTrafficCounter)
	}
	entry := t.entries[key]
	if entry == nil {
		entry = new(androidTrafficCounter)
		t.entries[key] = entry
	}
	entry.lastChange = time.Now()
	return entry
}

func (t *androidTraffic) blocked(owner string, decision androidRouteDecision) {
	t.mu.Lock()
	t.entry(androidTrafficKey{owner, decision.route, decision.reason})
	t.mu.Unlock()
}

func (t *androidTraffic) start(owner string, decision androidRouteDecision) *androidTrafficCounter {
	t.mu.Lock()
	defer t.mu.Unlock()
	entry := t.entry(androidTrafficKey{owner, decision.route, decision.reason})
	entry.dialing++
	return entry
}

func (t *androidTraffic) dialed(entry *androidTrafficCounter, success, failed bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	entry.dialing--
	if success {
		entry.active++
	}
	entry.failure = failed
	entry.lastChange = time.Now()
}

func (t *androidTraffic) end(entry *androidTrafficCounter, failed bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	entry.active--
	if failed {
		entry.failure = true
	}
	entry.lastChange = time.Now()
}

func (t *androidTraffic) run(ctx context.Context) {
	const interval = time.Second
	tick := time.NewTicker(interval)
	defer tick.Stop()
	last := time.Now()
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-tick.C:
			t.sample(now, now.Sub(last))
			last = now
		}
	}
}

func (t *androidTraffic) sample(now time.Time, elapsed time.Duration) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if elapsed <= 0 {
		return
	}
	index := t.nextSample
	t.window[index] = elapsed
	t.nextSample = (index + 1) % len(t.window)
	for key, entry := range t.entries {
		interval := androidTrafficBytes{entry.down.Swap(0), entry.up.Swap(0)}
		entry.recent[index] = interval
		entry.downBPS = androidBitsPerSecond(interval.down, elapsed)
		entry.upBPS = androidBitsPerSecond(interval.up, elapsed)
		if entry.active == 0 && entry.dialing == 0 && entry.downBPS == 0 && entry.upBPS == 0 &&
			now.Sub(entry.lastChange) >= 5*time.Second {
			delete(t.entries, key)
		}
	}
}

func androidBitsPerSecond(bytes int64, elapsed time.Duration) int64 {
	return int64(float64(bytes) * 8 / elapsed.Seconds())
}

func (t *androidTraffic) topApp() AndroidTopTraffic {
	t.mu.Lock()
	defer t.mu.Unlock()
	var elapsed time.Duration
	for _, interval := range t.window {
		elapsed += interval
	}
	if elapsed == 0 {
		return AndroidTopTraffic{}
	}

	apps := make(map[string]androidTrafficBytes)
	for key, entry := range t.entries {
		if key.App == "" {
			continue
		}
		total := apps[key.App]
		for _, interval := range entry.recent {
			total.down += interval.down
			total.up += interval.up
		}
		apps[key.App] = total
	}

	var app string
	var highest androidTrafficBytes
	for name, rate := range apps {
		total := rate.down + rate.up
		best := highest.down + highest.up
		if total > best || total > 0 && total == best && name < app {
			app, highest = name, rate
		}
	}
	return AndroidTopTraffic{app, androidBitsPerSecond(highest.down, elapsed), androidBitsPerSecond(highest.up, elapsed)}
}

func (t *androidTraffic) snapshot() []AndroidTrafficSample {
	t.mu.Lock()
	defer t.mu.Unlock()
	samples := make([]AndroidTrafficSample, 0, len(t.entries))
	for key, entry := range t.entries {
		status := "idle"
		switch {
		case key.Route == "reject":
			status = "blocked"
		case entry.active > 0:
			status = "active"
		case entry.dialing > 0:
			status = "connecting"
		case entry.failure:
			status = "failed"
		}
		samples = append(samples, AndroidTrafficSample{key, entry.downBPS, entry.upBPS, status})
	}
	return samples
}

type androidDNSConn struct {
	net.Conn
	counter *androidTrafficCounter
	end     func()
	trace   *androidTrace
}

func measureAndroidDNSConn(conn net.Conn, counter *androidTrafficCounter, end func(), trace *androidTrace) net.Conn {
	measured := &androidDNSConn{conn, counter, end, trace}
	if packet, ok := conn.(net.PacketConn); ok {
		return &androidDNSPacketConn{measured, packet}
	}
	return measured
}

func (c *androidDNSConn) Read(data []byte) (int, error) {
	n, err := c.Conn.Read(data)
	c.counter.down.Add(int64(n))
	if c.trace != nil {
		c.trace.down.Add(int64(n))
	}
	return n, err
}

func (c *androidDNSConn) Write(data []byte) (int, error) {
	n, err := c.Conn.Write(data)
	c.counter.up.Add(int64(n))
	if c.trace != nil {
		c.trace.up.Add(int64(n))
	}
	return n, err
}

func (c *androidDNSConn) Close() error {
	err := c.Conn.Close()
	c.end()
	return err
}

type androidDNSPacketConn struct {
	*androidDNSConn
	packet net.PacketConn
}

func (c *androidDNSPacketConn) ReadFrom(data []byte) (int, net.Addr, error) {
	n, addr, err := c.packet.ReadFrom(data)
	c.counter.down.Add(int64(n))
	if c.trace != nil {
		c.trace.down.Add(int64(n))
	}
	return n, addr, err
}

func (c *androidDNSPacketConn) WriteTo(data []byte, addr net.Addr) (int, error) {
	n, err := c.packet.WriteTo(data, addr)
	c.counter.up.Add(int64(n))
	if c.trace != nil {
		c.trace.up.Add(int64(n))
	}
	return n, err
}
