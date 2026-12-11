package engine

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync/atomic"
	"time"
)

type processOwner struct {
	path      string
	pid, uid  uint32
	start     uint64
	ancestors []string
}

type systemMatch struct {
	Type             string         `json:"type"`
	Mode             string         `json:"mode"`
	Rules            []systemMatch  `json:"rules"`
	Invert           bool           `json:"invert"`
	Inbound          []string       `json:"inbound"`
	CIDRs            []netip.Prefix `json:"ip_cidr"`
	Version          int            `json:"ip_version"`
	Port             []uint16       `json:"port"`
	Network          string         `json:"network"`
	Protocol         string         `json:"protocol"`
	Domain           []string       `json:"domain"`
	Suffix           []string       `json:"domain_suffix"`
	Paths            []string       `json:"process_path"`
	Names            []string       `json:"process_name"`
	PathRegex        []string       `json:"process_path_regex"`
	AncestorRegex    []string       `json:"ancestor_process_path_regex"`
	Action           string         `json:"action"`
	Outbound         string         `json:"outbound"`
	OverrideIP       netip.Addr     `json:"override_address"`
	OverridePort     uint16         `json:"override_port"`
	paths, ancestors []*regexp.Regexp
}

type childScope struct {
	Shared   bool     `json:"use_shared_routes"`
	Saved    []string `json:"saved_child_paths"`
	ID       string   `json:"application_id"`
	Name     string   `json:"application_name"`
	Patterns []string `json:"process_path_regex"`
	Excluded []string `json:"exclude_process_paths"`
	compiled []*regexp.Regexp
}

type localPermission struct {
	Parent string `json:"parent_id"`
	Path   string `json:"process_path"`
}

type systemPolicy struct {
	Rules           []systemMatch     `json:"rules"`
	Blocks          int               `json:"priority_block_count"`
	BeforePrompt    int               `json:"pre_prompt_rule_count"`
	Parents         []childScope      `json:"child_scope_parents"`
	LegacyParents   []childScope      `json:"prompts"`
	SharedPaths     []string          `json:"shared_child_paths"`
	SharedRules     []int             `json:"shared_process_rules"`
	ChildRules      map[int]string    `json:"child_rule_parents"`
	LocalChildren   bool              `json:"prompt_local_children"`
	AskUnknown      bool              `json:"ask_unknown_processes"`
	AskLocal        bool              `json:"prompt_local_connections"`
	AskUnattributed bool              `json:"control_unattributed_connections"`
	AskEvery        bool              `json:"prompt_every_connection"`
	Setup           bool              `json:"initial_prompt_required"`
	Socket          string            `json:"socket_path"`
	LocalOutbound   string            `json:"local_outbound"`
	IPRules         map[string]string `json:"unattributed_ip_routes"`
	LocalNetworks   []struct {
		Prefix   netip.Prefix `json:"prefix"`
		Outbound string       `json:"outbound"`
	} `json:"local_networks"`
	Permissions       []localPermission `json:"local_permissions"`
	NativePermissions []localPermission `json:"native_local_permissions"`
	KnownPaths        []string          `json:"known_process_paths"`
	KnownPatterns     []string          `json:"known_process_path_regex"`
	ResolvedLocal     []string          `json:"resolved_local_paths"`
	BypassDomains     []string          `json:"prompt_bypass_domains"`
	BypassSuffixes    []string          `json:"prompt_bypass_domain_suffixes"`
	known             []*regexp.Regexp
	sniff             bool
}

type managedFlow struct {
	owner           processOwner
	destination     netip.AddrPort
	network, domain string
	local           bool
}

func compilePatterns(values []string) ([]*regexp.Regexp, error) {
	patterns := make([]*regexp.Regexp, 0, len(values))
	for _, value := range values {
		pattern, err := regexp.Compile(value)
		if err != nil {
			return nil, err
		}
		patterns = append(patterns, pattern)
	}
	return patterns, nil
}

func (rule *systemMatch) compile(routes map[string]bool, rejected map[string]error) error {
	if rule.Type != "" && rule.Type != "default" && rule.Type != "logical" ||
		rule.Type == "logical" && (len(rule.Rules) == 0 || rule.Mode != "and" && rule.Mode != "or") {
		return fmt.Errorf("unsupported system rule type %q", rule.Type)
	}
	switch rule.Action {
	case "", "reject", "sniff", "hijack-dns":
	case "route":
		if !(len(rule.Inbound) == 1 && rule.Inbound[0] == "ipfeat-updater") {
			if err := validateSystemRoute(nativeRouteTag(rule.Outbound), routes, rejected); err != nil {
				return err
			}
		}
	default:
		return fmt.Errorf("unsupported system action %q", rule.Action)
	}
	var err error
	rule.paths, err = compilePatterns(rule.PathRegex)
	if err != nil {
		return err
	}
	rule.ancestors, err = compilePatterns(rule.AncestorRegex)
	if err != nil {
		return err
	}
	for i := range rule.Rules {
		if err := rule.Rules[i].compile(routes, rejected); err != nil {
			return err
		}
	}
	return nil
}

func validateSystemRoute(tag string, routes map[string]bool, rejected map[string]error) error {
	if err := rejected[tag]; err != nil {
		return fmt.Errorf("route %q: %w", tag, err)
	}
	if !routes[tag] {
		return fmt.Errorf("unsupported route %q in system policy", tag)
	}
	return nil
}

func readSystemPolicy(data []byte, routes map[string]bool, rejected map[string]error) (*systemPolicy, error) {
	var policy systemPolicy
	reader := json.NewDecoder(bytes.NewReader(data))
	reader.DisallowUnknownFields()
	if err := reader.Decode(&policy); err != nil {
		return nil, err
	}
	if err := reader.Decode(new(json.RawMessage)); err != io.EOF {
		return nil, fmt.Errorf("unexpected data after system policy")
	}
	if policy.Blocks < 0 || policy.BeforePrompt < policy.Blocks || policy.BeforePrompt > len(policy.Rules) {
		return nil, fmt.Errorf("invalid system policy priorities")
	}
	var err error
	policy.Permissions = append(policy.Permissions, policy.NativePermissions...)
	policy.known, err = compilePatterns(policy.KnownPatterns)
	if err != nil {
		return nil, err
	}
	for i := range policy.Parents {
		scope := &policy.Parents[i]
		scope.compiled, err = compilePatterns(scope.Patterns)
		if err != nil {
			return nil, err
		}
	}
	for i := range policy.Rules {
		rule := &policy.Rules[i]
		if err := rule.compile(routes, rejected); err != nil {
			return nil, fmt.Errorf("system rule %d: %w", i+1, err)
		}
		policy.sniff = policy.sniff || rule.Action == "sniff"
	}
	return &policy, nil
}

func nativeRouteTag(tag string) string {
	// The native TUN already chooses the best directly connected interface.
	if tag == "ipfeat-local-direct" || strings.HasPrefix(tag, "ipfeat-lan-") {
		return "direct"
	}
	return tag
}

func anyPattern(patterns []*regexp.Regexp, path string) bool {
	return path != "" && slices.ContainsFunc(patterns, func(pattern *regexp.Regexp) bool { return pattern.MatchString(path) })
}

func (rule *systemMatch) matches(flow managedFlow) bool {
	if rule.Type == "logical" {
		matched := rule.Mode == "and"
		for i := range rule.Rules {
			item := rule.Rules[i].matches(flow)
			if item != matched {
				return item != rule.Invert
			}
		}
		return matched != rule.Invert
	}
	ip := flow.destination.Addr()
	port := flow.destination.Port()
	owner := flow.owner
	matched := (len(rule.Inbound) == 0 || slices.Contains(rule.Inbound, "ipfeat-tun")) &&
		(rule.Version == 0 || (rule.Version == 4) == ip.Is4()) &&
		(len(rule.Port) == 0 || slices.Contains(rule.Port, port)) &&
		(rule.Network == "" || rule.Network == flow.network) &&
		(rule.Protocol == "" || rule.Protocol == "dns" && port == 53) &&
		(len(rule.CIDRs) == 0 || slices.ContainsFunc(rule.CIDRs, func(prefix netip.Prefix) bool { return prefix.Contains(ip) })) &&
		(len(rule.Paths) == 0 || slices.Contains(rule.Paths, owner.path)) &&
		(len(rule.Names) == 0 || slices.Contains(rule.Names, filepath.Base(owner.path))) &&
		(len(rule.paths) == 0 || anyPattern(rule.paths, owner.path)) &&
		(len(rule.ancestors) == 0 || slices.ContainsFunc(owner.ancestors, func(path string) bool { return anyPattern(rule.ancestors, path) })) &&
		(len(rule.Domain) == 0 || slices.Contains(rule.Domain, flow.domain)) &&
		(len(rule.Suffix) == 0 || slices.ContainsFunc(rule.Suffix, func(suffix string) bool {
			return strings.HasSuffix(flow.domain, suffix) && len(flow.domain) > len(suffix)
		}))
	return matched != rule.Invert
}

func (policy *systemPolicy) scope(owner processOwner) *childScope {
	var selected *childScope
	var selectedPath string
	for _, path := range owner.ancestors {
		if selected != nil {
			bundle, executable, found := strings.Cut(path, ".app/Contents/MacOS/")
			if !found || executable == "" || strings.Contains(executable, "/") || !strings.HasPrefix(selectedPath, bundle+".app/") {
				continue
			}
		}
		for i := range policy.Parents {
			parent := &policy.Parents[i]
			if anyPattern(parent.compiled, path) && !anyPattern(parent.compiled, owner.path) {
				selected, selectedPath = parent, path
				break
			}
		}
	}
	return selected
}

func (policy *systemPolicy) match(flow managedFlow, parent *childScope, start, end int) Decision {
	for i := start; i < end; i++ {
		if id, specific := policy.ChildRules[i]; specific {
			if parent == nil || parent.Shared || parent.ID != id {
				continue
			}
		} else if parent != nil && !parent.Shared && slices.Contains(policy.SharedRules, i) {
			continue
		}
		rule := &policy.Rules[i]
		if (rule.Action != "route" && rule.Action != "reject") || !rule.matches(flow) {
			continue
		}
		if rule.Action == "reject" {
			return Decision{Route: "reject"}
		}
		result := Decision{Route: nativeRouteTag(rule.Outbound)}
		if rule.OverrideIP.IsValid() && rule.OverridePort != 0 {
			result.Target = netip.AddrPortFrom(rule.OverrideIP, rule.OverridePort)
		}
		return result
	}
	return Decision{}
}

func (policy *systemPolicy) allowLAN(owner processOwner, parent *childScope) bool {
	for _, permission := range policy.Permissions {
		if parent == nil && permission.Parent == "" &&
			(permission.Path == owner.path || slices.Contains(owner.ancestors, permission.Path)) {
			return true
		}
		if parent == nil {
			continue
		}
		if permission.Parent == "" && (parent.Shared && permission.Path == owner.path ||
			slices.Contains(owner.ancestors, permission.Path) && anyPattern(parent.compiled, permission.Path)) {
			return true
		}
		if !parent.Shared && permission.Parent == parent.ID && permission.Path == owner.path {
			return true
		}
	}
	return false
}

type liveSystemPolicy struct {
	current                 atomic.Pointer[systemPolicy]
	path, ack, promptSocket string
	routes                  map[string]bool
	rejected                map[string]error
	file                    os.FileInfo
	digest                  [32]byte
}

func (live *liveSystemPolicy) reload() error {
	info, err := os.Stat(live.path)
	if err != nil {
		return err
	}
	if info.Size() > 128*1024*1024 {
		return fmt.Errorf("system policy exceeds 128 MiB")
	}
	if live.file != nil && os.SameFile(info, live.file) && info.ModTime() == live.file.ModTime() && info.Size() == live.file.Size() {
		return nil
	}
	file, err := os.Open(live.path)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err = file.Stat()
	if err != nil {
		return err
	}
	data, err := io.ReadAll(io.LimitReader(file, 128*1024*1024+1))
	if err != nil {
		return err
	}
	if len(data) > 128*1024*1024 {
		return fmt.Errorf("system policy exceeds 128 MiB")
	}
	digest := sha256.Sum256(data)
	if digest != live.digest {
		policy, err := readSystemPolicy(data, live.routes, live.rejected)
		if err != nil {
			return err
		}
		if policy.Socket != live.promptSocket {
			return fmt.Errorf("prompt socket changed in the system policy")
		}
		previous := live.current.Swap(policy)
		if live.ack != "" {
			if err := publishPolicyDigest(live.ack, digest); err != nil {
				live.current.Store(previous)
				return err
			}
		}
		live.digest = digest
	}
	live.file = info
	return nil
}

func publishPolicyDigest(path string, digest [32]byte) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".ipfeat-policy-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	_, err = fmt.Fprintf(file, "%d %x\n", os.Getpid(), digest)
	if err == nil {
		err = file.Chmod(0644)
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

func (live *liveSystemPolicy) watch(ctx context.Context) {
	ticker := time.NewTicker(120 * time.Millisecond)
	defer ticker.Stop()
	lastError := ""
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if err := live.reload(); err != nil {
				if err.Error() != lastError {
					fmt.Fprintln(os.Stderr, "ipFeat policy update rejected:", err)
					lastError = err.Error()
				}
			} else {
				lastError = ""
			}
		}
	}
}
