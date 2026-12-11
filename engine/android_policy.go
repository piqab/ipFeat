package engine

import "net/netip"

type androidAppRule struct {
	Route string `json:"route"`
	Group string `json:"group"`
	Local bool   `json:"local"`
}

type androidRules struct {
	available  map[string]bool
	serviceDNS netip.AddrPort
	Default    string                    `json:"default"`
	Apps       map[string]androidAppRule `json:"apps"`
	Groups     map[string]string         `json:"groups"`
	Unknown    bool                      `json:"unknown"`
	Every      bool                      `json:"every"`
	IPs        map[string]string         `json:"ips"`
}

func isAndroidLocal(address netip.Addr) bool {
	return address.IsPrivate() || address.IsLoopback() || address.IsLinkLocalUnicast() || address.IsMulticast()
}

func androidAvailableRoutes(transports systemTransports) map[string]bool {
	routes := transports.routes()
	routes["direct"], routes["reject"] = true, true
	for tag := range transports.errors() {
		delete(routes, tag)
	}
	return routes
}

func (r *androidRules) usable(route string) string {
	if !r.available[route] {
		return "reject"
	}
	return route
}

type androidRouteDecision struct {
	route  string
	reason string
}

func (r *androidRules) explicitBlockReason(app androidAppRule, ip string) string {
	switch {
	case app.Route == "reject":
		return "app"
	case app.Route == "" && r.Groups[app.Group] == "reject":
		return "group"
	case ip == "reject":
		return "ip"
	default:
		return ""
	}
}

func (r *androidRules) ipRoute(destination netip.AddrPort) string {
	if destination == r.serviceDNS {
		return ""
	}
	return r.IPs[destination.Addr().String()]
}

func (r *androidRules) blocksActiveFlow(owner string, destination netip.AddrPort) bool {
	return r.explicitBlockReason(r.Apps[owner], r.ipRoute(destination)) != ""
}

func (r *androidRules) checkedDecision(decision androidRouteDecision) androidRouteDecision {
	switch {
	case decision.route == "":
		return androidRouteDecision{"reject", "no_rule"}
	case r.usable(decision.route) == "reject" && decision.route != "reject":
		return androidRouteDecision{"reject", "unavailable"}
	default:
		return decision
	}
}

func (r *androidRules) choose(identity string, destination netip.AddrPort, domainRoute func() string, ask func(bool) string) androidRouteDecision {
	app, listed := r.Apps[identity]
	group := r.Groups[app.Group]
	address := destination.Addr()
	ip := r.ipRoute(destination)
	if reason := r.explicitBlockReason(app, ip); reason != "" {
		return androidRouteDecision{"reject", reason}
	}

	local := isAndroidLocal(address)
	decision := androidRouteDecision{app.Route, "app"}
	if decision.route == "" && ip != "" {
		decision = androidRouteDecision{ip, "ip"}
	}
	if local && destination.Port() != 53 && app.Local && (app.Route == "" || r.usable(app.Route) != "reject") {
		decision = androidRouteDecision{"direct", "local"}
	}
	if decision.route == "" && identity != "" && (!local || destination.Port() == 53) {
		decision = androidRouteDecision{domainRoute(), "domain"}
	}
	if decision.route == "" {
		decision = androidRouteDecision{group, "group"}
	}
	if decision.route == "" && identity == "" {
		decision = androidRouteDecision{r.Default, "default"}
	}

	dns := destination.Port() == 53
	every := !dns && identity != "" && r.Every
	if every || identity != "" && r.Unknown && !listed && decision.route == "" {
		switch choice := ask(every); choice {
		case "":
			return androidRouteDecision{"reject", "no_answer"}
		case "configured":
			// Explicitly apply the configured route below.
		default:
			return r.checkedDecision(androidRouteDecision{choice, "request"})
		}
	}
	return r.checkedDecision(decision)
}
