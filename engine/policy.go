package engine

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"strings"

	_ "modernc.org/sqlite"
)

type Layer string

const (
	Block       Layer = "block"
	Redirect    Layer = "redirect"
	Domain      Layer = "domain"
	PersonalIP  Layer = "personalIP"
	Commands    Layer = "commands"
	Application Layer = "personalApplication"
	IPGroup     Layer = "ipGroup"
	AppGroup    Layer = "applicationGroup"
)

var movableLayers = []Layer{PersonalIP, Commands, Application, IPGroup, AppGroup}

type Rule struct {
	ID       string         `json:"id"`
	Layer    Layer          `json:"layer"`
	Kind     string         `json:"kind"`
	Match    string         `json:"match"`
	Owner    string         `json:"owner,omitempty"`
	Port     uint16         `json:"port,omitempty"`
	Route    string         `json:"route"`
	Target   netip.AddrPort `json:"target,omitzero"`
	Position int            `json:"position,omitempty"`
}

type Flow struct {
	IP        netip.Addr
	Domain    string
	Port      uint16
	Process   string
	Ancestors []string
}

type Decision struct {
	Route  string         `json:"route"`
	RuleID string         `json:"rule_id,omitempty"`
	Layer  Layer          `json:"layer,omitempty"`
	Target netip.AddrPort `json:"target,omitzero"`
}

type Policy struct {
	db *sql.DB
}

func OpenPolicy(ctx context.Context, path string) (*Policy, error) {
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	_, err = db.ExecContext(ctx, `
		PRAGMA busy_timeout = 5000;
		CREATE TABLE IF NOT EXISTS rules (
			id TEXT PRIMARY KEY, layer TEXT NOT NULL, kind TEXT NOT NULL,
			match_key TEXT NOT NULL, owner TEXT NOT NULL, port INTEGER NOT NULL,
			route TEXT NOT NULL, target TEXT NOT NULL, position INTEGER NOT NULL
		);
		CREATE INDEX IF NOT EXISTS rule_lookup ON rules(kind, match_key);
		CREATE TABLE IF NOT EXISTS priority (id INTEGER PRIMARY KEY CHECK(id = 1), layers TEXT NOT NULL);
	`)
	if err != nil {
		db.Close()
		return nil, err
	}
	return &Policy{db: db}, nil
}

func (p *Policy) Close() error { return p.db.Close() }

type PolicyUpdate struct {
	Upsert []Rule
	Remove []string
	Order  []Layer
}

// Apply commits the whole change as one transaction. An empty Order leaves the saved order in place.
func (p *Policy) Apply(ctx context.Context, update PolicyUpdate, routes map[string]bool) error {
	normalizedRules := make([]Rule, len(update.Upsert))
	for i, rule := range update.Upsert {
		normalized, err := normalizeRule(rule, routes)
		if err != nil {
			return fmt.Errorf("rule %d: %w", i+1, err)
		}
		normalizedRules[i] = normalized
	}
	var order []byte
	if len(update.Order) != 0 {
		if len(update.Order) != len(movableLayers) {
			return errors.New("routing priority must include every movable layer")
		}
		seen := make(map[Layer]bool, len(movableLayers))
		for _, layer := range movableLayers {
			seen[layer] = true
		}
		for _, layer := range update.Order {
			if !seen[layer] {
				return errors.New("unknown or duplicate routing layer")
			}
			delete(seen, layer)
		}
		var err error
		order, err = json.Marshal(update.Order)
		if err != nil {
			return err
		}
	}
	tx, err := p.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if order != nil {
		if _, err := tx.ExecContext(ctx, "INSERT INTO priority VALUES (1, ?) ON CONFLICT(id) DO UPDATE SET layers=excluded.layers", string(order)); err != nil {
			return err
		}
	}
	for _, id := range update.Remove {
		if _, err := tx.ExecContext(ctx, "DELETE FROM rules WHERE id = ?", id); err != nil {
			return err
		}
	}
	stmt, err := tx.PrepareContext(ctx, `INSERT INTO rules VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET layer=excluded.layer, kind=excluded.kind, match_key=excluded.match_key,
		owner=excluded.owner, port=excluded.port, route=excluded.route, target=excluded.target, position=excluded.position`)
	if err != nil {
		return err
	}
	defer stmt.Close()
	for _, rule := range normalizedRules {
		target := ""
		if rule.Target.IsValid() {
			target = rule.Target.String()
		}
		if _, err := stmt.ExecContext(ctx, rule.ID, rule.Layer, rule.Kind, rule.Match, rule.Owner,
			rule.Port, rule.Route, target, rule.Position); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func normalizeRule(rule Rule, routes map[string]bool) (Rule, error) {
	if rule.ID == "" || len(rule.ID) > 256 || rule.Match == "" || len(rule.Match) > 4096 || len(rule.Owner) > 4096 {
		return Rule{}, errors.New("invalid routing rule identity")
	}
	if rule.Layer == Block {
		if rule.Route != "reject" {
			return Rule{}, errors.New("block rules must reject")
		}
	} else if !routes[rule.Route] {
		return Rule{}, errors.New("unknown outbound route")
	}
	switch rule.Layer {
	case Redirect:
		if rule.Kind != "domain" || rule.Owner == "" || rule.Port == 0 || !rule.Target.IsValid() || rule.Target.Port() == 0 {
			return Rule{}, errors.New("invalid application redirect")
		}
	case Domain:
		if rule.Kind != "domain" || rule.Owner != "" || rule.Port != 0 {
			return Rule{}, errors.New("invalid domain rule")
		}
	case PersonalIP, IPGroup:
		if rule.Kind != "ip" {
			return Rule{}, errors.New("IP rules require an address")
		}
	case Commands, Application, AppGroup:
		if rule.Kind != "process" {
			return Rule{}, errors.New("application rules require a process identity")
		}
	case Block:
	default:
		return Rule{}, errors.New("invalid routing layer")
	}
	if rule.Layer != Redirect && rule.Target.IsValid() {
		return Rule{}, errors.New("destination override requires a redirect")
	}
	switch rule.Kind {
	case "ip":
		ip, err := netip.ParseAddr(rule.Match)
		if err != nil || ip.Zone() != "" {
			return Rule{}, errors.New("invalid IP address")
		}
		rule.Match = ip.Unmap().String()
	case "domain":
		rule.Match = domainKey(rule.Match)
		if !validDomain(strings.TrimPrefix(rule.Match, "*.")) {
			return Rule{}, errors.New("invalid domain pattern")
		}
	case "process":
	default:
		return Rule{}, errors.New("invalid rule match type")
	}
	return rule, nil
}

func (p *Policy) Route(ctx context.Context, flow Flow, defaultRoute string) (Decision, error) {
	tx, err := p.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return Decision{}, err
	}
	defer tx.Rollback()
	order := movableLayers
	var rawOrder string
	switch err := tx.QueryRowContext(ctx, "SELECT layers FROM priority WHERE id = 1").Scan(&rawOrder); {
	case errors.Is(err, sql.ErrNoRows):
	case err != nil:
		return Decision{}, err
	default:
		order = nil
		if err := json.Unmarshal([]byte(rawOrder), &order); err != nil {
			return Decision{}, err
		}
	}
	rank := map[Layer]int{Block: 0, Redirect: 1, Domain: 2}
	for index, layer := range order {
		rank[layer] = index + 3
	}

	keys := map[string][]string{}
	ip := flow.IP.Unmap()
	if ip.IsValid() {
		keys["ip"] = []string{ip.String()}
	}
	if flow.Process != "" {
		keys["process"] = []string{flow.Process}
	}
	domain := domainKey(flow.Domain)
	if validDomain(domain) {
		keys["domain"] = []string{domain}
		for _, suffix := range domainSuffixes(domain) {
			keys["domain"] = append(keys["domain"], "*."+suffix)
		}
	}
	keyJSON, err := json.Marshal(keys)
	if err != nil {
		return Decision{}, err
	}
	rows, err := tx.QueryContext(ctx, `
		SELECT rules.id, layer, kind, match_key, owner, port, route, target, position
		FROM json_each(?) AS kinds
		CROSS JOIN json_each(kinds.value) AS keys
		CROSS JOIN rules ON rules.kind = kinds.key AND rules.match_key = keys.value
	`, string(keyJSON))
	if err != nil {
		return Decision{}, err
	}
	defer rows.Close()
	var winner Rule
	for rows.Next() {
		var rule Rule
		var target string
		if err := rows.Scan(&rule.ID, &rule.Layer, &rule.Kind, &rule.Match, &rule.Owner, &rule.Port,
			&rule.Route, &target, &rule.Position); err != nil {
			return Decision{}, err
		}
		if rule.Port != 0 && rule.Port != flow.Port ||
			rule.Owner != "" && rule.Owner != flow.Process && !contains(flow.Ancestors, rule.Owner) ||
			rule.Layer == Domain && (ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsMulticast()) {
			continue
		}
		if target != "" {
			rule.Target, err = netip.ParseAddrPort(target)
			if err != nil {
				return Decision{}, err
			}
		}
		if winner.ID == "" || preceding(rule, winner, rank) {
			winner = rule
		}
	}
	if err := rows.Err(); err != nil {
		return Decision{}, err
	}
	if winner.ID == "" {
		return Decision{Route: defaultRoute}, nil
	}
	return Decision{Route: winner.Route, RuleID: winner.ID, Layer: winner.Layer, Target: winner.Target}, nil
}

func preceding(a, b Rule, rank map[Layer]int) bool {
	if rank[a.Layer] != rank[b.Layer] {
		return rank[a.Layer] < rank[b.Layer]
	}
	if a.Layer == Domain && len(a.Match) != len(b.Match) {
		return len(a.Match) > len(b.Match)
	}
	if a.Position != b.Position {
		return a.Position < b.Position
	}
	return a.ID < b.ID
}

func domainKey(value string) string { return strings.TrimSuffix(strings.ToLower(value), ".") }

func validDomain(value string) bool {
	if len(value) == 0 || len(value) > 253 {
		return false
	}
	for _, label := range strings.Split(value, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, ch := range label {
			if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '-') {
				return false
			}
		}
	}
	return true
}

func domainSuffixes(value string) []string {
	var suffixes []string
	for {
		_, suffix, found := strings.Cut(value, ".")
		if !found {
			return suffixes
		}
		suffixes = append(suffixes, suffix)
		value = suffix
	}
}

func contains(values []string, target string) bool {
	for _, value := range values {
		if target == value {
			return true
		}
	}
	return false
}
