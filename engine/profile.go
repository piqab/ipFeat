package engine

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
)

type Outbound struct {
	Tag      string `json:"tag"`
	Type     string `json:"type"`
	Server   string `json:"server,omitempty"`
	Port     uint16 `json:"server_port,omitempty"`
	Method   string `json:"method,omitempty"`
	Password string `json:"password,omitempty"`
}

type Profile struct {
	Version   int        `json:"version"`
	Name      string     `json:"name"`
	Default   string     `json:"default_route"`
	Outbound  []Outbound `json:"outbounds"`
	Rules     []Rule     `json:"rules,omitempty"`
	BlockIPv6 bool       `json:"block_ipv6,omitempty"`
	Priority  []Layer    `json:"priority_order,omitempty"`
}

func ReadProfile(reader io.Reader) (Profile, error) {
	var profile Profile
	decoder := json.NewDecoder(reader)
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&profile); err != nil {
		return Profile{}, fmt.Errorf("invalid ipFeat profile: %w", err)
	}
	var trailing json.RawMessage
	if err := decoder.Decode(&trailing); err != io.EOF {
		return Profile{}, errors.New("unexpected content after ipFeat profile")
	}
	return profile, profile.Validate()
}

func (p Profile) Validate() error {
	if p.Version != 1 || p.Name == "" || len(p.Name) > 256 {
		return errors.New("invalid ipFeat profile version or name")
	}
	known := map[string]bool{"reject": true, "direct": true}
	seen := map[string]bool{}
	for _, outbound := range p.Outbound {
		if outbound.Tag == "" || len(outbound.Tag) > 256 || outbound.Tag == "reject" || seen[outbound.Tag] {
			return errors.New("invalid or duplicate outbound tag")
		}
		if outbound.Tag == "direct" && outbound.Type != "direct" {
			return errors.New("the direct tag is reserved for direct connections")
		}
		switch outbound.Type {
		case "direct":
			if outbound.Server != "" || outbound.Port != 0 || outbound.Method != "" || outbound.Password != "" {
				return errors.New("direct routes cannot have server settings")
			}
		case "shadowsocks":
			host := outbound.Server
			ip, err := netip.ParseAddr(host)
			if outbound.Port == 0 || outbound.Method == "" || outbound.Password == "" ||
				(err != nil && !validDomain(domainKey(host))) || (err == nil && ip.Zone() != "") {
				return errors.New("invalid Shadowsocks settings")
			}
		default:
			return errors.New("unsupported outbound protocol")
		}
		seen[outbound.Tag] = true
		known[outbound.Tag] = true
	}
	if !known[p.Default] {
		return errors.New("unknown default outbound")
	}
	ruleIDs := make(map[string]bool, len(p.Rules))
	for _, rule := range p.Rules {
		if rule.Layer != Domain && rule.Layer != PersonalIP && rule.Layer != IPGroup && rule.Layer != Block ||
			rule.Kind != "domain" && rule.Kind != "ip" || rule.Owner != "" {
			return errors.New("portable rules must match an IP or domain")
		}
		if ruleIDs[rule.ID] {
			return errors.New("duplicate portable rule identifier")
		}
		ruleIDs[rule.ID] = true
		if _, err := normalizeRule(rule, known); err != nil {
			return err
		}
	}
	return nil
}

func (p Profile) Routes() map[string]bool {
	routes := map[string]bool{"direct": true, "reject": true}
	for _, outbound := range p.Outbound {
		routes[outbound.Tag] = true
	}
	return routes
}

func (o Outbound) address() string {
	return net.JoinHostPort(o.Server, strconv.Itoa(int(o.Port)))
}

// ImportSingBoxProfile accepts the portable routing subset emitted by ipFeat's QR exporter.
func ImportSingBoxProfile(name string, configuration []byte) (Profile, error) {
	var document struct {
		Outbounds []json.RawMessage
		Route     json.RawMessage
	}
	if err := json.Unmarshal(configuration, &document); err != nil {
		return Profile{}, errors.New("invalid sing-box profile")
	}
	var routing struct {
		Final               string
		Rules               []json.RawMessage
		AutoDetectInterface bool `json:"auto_detect_interface"`
	}
	decoder := json.NewDecoder(bytes.NewReader(document.Route))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&routing); err != nil {
		return Profile{}, errors.New("unsupported sing-box routing settings")
	}
	profile := Profile{Version: 1, Name: name, Default: routing.Final}
	for index, wire := range document.Outbounds {
		var outbound Outbound
		decoder := json.NewDecoder(bytes.NewReader(wire))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&outbound); err != nil {
			return Profile{}, fmt.Errorf("unsupported settings on outbound %d", index+1)
		}
		profile.Outbound = append(profile.Outbound, outbound)
	}
	for index, wire := range routing.Rules {
		var rule struct {
			Action       string
			Outbound     string
			Domain       []string
			DomainSuffix []string `json:"domain_suffix"`
			Protocol     string
			Port         *uint16
			IPVersion    int `json:"ip_version"`
		}
		decoder := json.NewDecoder(bytes.NewReader(wire))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&rule); err != nil {
			return Profile{}, fmt.Errorf("unsupported settings on rule %d", index+1)
		}
		hasDomain := len(rule.Domain)+len(rule.DomainSuffix) > 0
		if !hasDomain && rule.Outbound == "" && (rule.Action == "sniff" && rule.Protocol == "" && rule.Port == nil && rule.IPVersion == 0 ||
			rule.Action == "hijack-dns" && rule.IPVersion == 0 && (rule.Protocol == "dns" && rule.Port == nil || rule.Protocol == "" && rule.Port != nil && *rule.Port == 53)) {
			continue
		}
		if !hasDomain && rule.Outbound == "" && rule.Action == "reject" && rule.IPVersion == 6 && rule.Protocol == "" && rule.Port == nil {
			profile.BlockIPv6 = true
			continue
		}
		if !hasDomain || rule.Action != "route" || rule.Outbound == "" || rule.Protocol != "" || rule.Port != nil || rule.IPVersion != 0 {
			return Profile{}, fmt.Errorf("unsupported route rule %d", index+1)
		}
		patterns := append([]string(nil), rule.Domain...)
		for _, suffix := range rule.DomainSuffix {
			if len(suffix) < 2 || suffix[0] != '.' {
				return Profile{}, fmt.Errorf("unsupported domain suffix in rule %d", index+1)
			}
			patterns = append(patterns, "*"+suffix)
		}
		for patternIndex, pattern := range patterns {
			profile.Rules = append(profile.Rules, Rule{ID: fmt.Sprintf("domain-%d-%d", index, patternIndex), Layer: Domain,
				Kind: "domain", Match: pattern, Route: rule.Outbound, Position: index})
		}
	}
	return profile, profile.Validate()
}
