//go:build darwin && !ios

package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

type systemPromptRequest struct {
	ID              string   `json:"id"`
	Kind            string   `json:"kind"`
	ApplicationID   string   `json:"application_id,omitempty"`
	ApplicationName string   `json:"application_name,omitempty"`
	Command         string   `json:"command_path"`
	Parent          string   `json:"parent_path,omitempty"`
	Destination     string   `json:"destination"`
	Local           bool     `json:"local_destination,omitempty"`
	LocalDecision   bool     `json:"local_decision,omitempty"`
	Every           bool     `json:"every_connection,omitempty"`
	Native          bool     `json:"native_system"`
	Routes          []string `json:"available_routes"`
}

type systemPromptReply struct {
	ID      string `json:"id"`
	Route   string `json:"route"`
	Default bool   `json:"use_default"`
}

type waitingPrompt struct {
	done  chan struct{}
	reply systemPromptReply
}

type systemPrompts struct {
	ctx      context.Context
	mu       sync.Mutex
	pending  map[string]*waitingPrompt
	sequence atomic.Uint64
	routes   []string
}

func (policy *systemPolicy) promptFor(flow managedFlow, parent *childScope) (systemPromptRequest, string) {
	owner, address := flow.owner, flow.destination.Addr()
	request := systemPromptRequest{Native: true, Destination: flow.destination.String(), Local: flow.local,
		Every: policy.AskEvery, Command: owner.path}
	if len(owner.ancestors) > 0 {
		request.Parent = owner.ancestors[0]
	}
	if policy.Socket == "" || owner.pid == uint32(os.Getpid()) || filepath.Base(owner.path) == "ipFeat" ||
		flow.destination.Port() == 53 || flow.local && (address.IsLoopback() || address.IsMulticast()) {
		return request, ""
	}
	if policy.Setup && !flow.local {
		request.Kind = "setup"
		return request, "setup"
	}
	if owner.path == "" && !policy.AskUnattributed {
		return request, ""
	}
	if !request.Every && parent == nil {
		if _, saved := policy.IPRules[address.String()]; saved {
			return request, ""
		}
	}
	key := fmt.Sprintf("%d:%d:%d:%s", owner.uid, owner.pid, owner.start, owner.path)
	if parent != nil {
		request.ApplicationID, request.ApplicationName = parent.ID, parent.Name
		request.Kind = "child"
		saved := slices.Contains(parent.Saved, owner.path)
		if parent.Shared {
			request.Kind = "shared_child"
			saved = slices.Contains(policy.SharedPaths, owner.path)
			key = owner.path
		} else {
			key = parent.ID + "\x00" + owner.path
		}
		if flow.local {
			request.LocalDecision = true
			if !request.Every && !policy.LocalChildren && saved {
				return request, ""
			}
			key += "\x00lan"
		} else if saved && !request.Every {
			return request, ""
		}
		return request, key
	}
	if request.Every {
		request.Kind = "every"
		if owner.path == "" {
			request.Kind = "every_unattributed"
		}
		request.LocalDecision = flow.local && owner.path != ""
		return request, key
	}
	if owner.path == "" {
		request.Kind = "unattributed"
		if flow.local {
			request.Kind = "local_unattributed"
		}
		return request, "flow"
	}
	known := slices.Contains(policy.KnownPaths, owner.path) || anyPattern(policy.known, owner.path)
	if flow.local {
		if policy.AskLocal || policy.LocalChildren {
			request.Kind, request.LocalDecision = "local", true
			return request, key + "\x00lan"
		}
		return request, ""
	}
	if policy.AskUnknown && !known &&
		!slices.Contains(policy.BypassDomains, flow.domain) &&
		!slices.ContainsFunc(policy.BypassSuffixes, func(suffix string) bool {
			return strings.HasSuffix(flow.domain, suffix) && len(flow.domain) > len(suffix)
		}) {
		request.Kind = "unknown"
		return request, key
	}
	return request, ""
}

func (broker *systemPrompts) ask(ctx context.Context, socket string, request systemPromptRequest, key string) systemPromptReply {
	if request.Every || key == "flow" {
		key = fmt.Sprintf("flow-%d", broker.sequence.Add(1))
	}
	broker.mu.Lock()
	pending := broker.pending[key]
	if pending == nil {
		if len(broker.pending) >= 256 {
			broker.mu.Unlock()
			return systemPromptReply{Default: true}
		}
		pending = &waitingPrompt{done: make(chan struct{})}
		broker.pending[key] = pending
		request.ID = fmt.Sprintf("native-%d", broker.sequence.Add(1))
		request.Routes = broker.routes
		go func() {
			reply := askRouteWindow(broker.ctx, socket, request)
			broker.mu.Lock()
			pending.reply = reply
			delete(broker.pending, key)
			close(pending.done)
			broker.mu.Unlock()
		}()
	}
	broker.mu.Unlock()
	select {
	case <-pending.done:
		return pending.reply
	case <-ctx.Done():
		return systemPromptReply{Route: "reject"}
	}
}

func askRouteWindow(ctx context.Context, path string, request systemPromptRequest) systemPromptReply {
	fallback := systemPromptReply{Default: true}
	info, err := os.Lstat(path)
	if err != nil || info.Mode()&os.ModeSocket == 0 || info.Mode().Perm() != 0600 {
		return fallback
	}
	owner, ok := info.Sys().(*syscall.Stat_t)
	if !ok || owner.Uid == 0 {
		return fallback
	}
	dialer := net.Dialer{Timeout: 500 * time.Millisecond}
	conn, err := dialer.DialContext(ctx, "unix", path)
	if err != nil {
		return fallback
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	raw, err := conn.(*net.UnixConn).SyscallConn()
	if err != nil {
		return fallback
	}
	var credential *unix.Xucred
	var credentialError error
	err = raw.Control(func(fd uintptr) {
		credential, credentialError = unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	})
	if err != nil || credentialError != nil || credential == nil || credential.Uid != owner.Uid {
		return fallback
	}
	_ = conn.SetWriteDeadline(time.Now().Add(time.Second))
	if err := json.NewEncoder(conn).Encode(request); err != nil {
		return fallback
	}
	var reply systemPromptReply
	// A visible window owns the decision. Keep the channel open until the user responds or the service stops.
	if err := json.NewDecoder(io.LimitReader(conn, 4096)).Decode(&reply); err != nil || reply.ID != request.ID {
		return fallback
	}
	if reply.Default || reply.Route == "reject" || reply.Route == "ipfeat-local-direct" || slices.Contains(request.Routes, reply.Route) {
		return reply
	}
	return fallback
}
