package engine

import "net/netip"

type androidAppRule struct {
	Route string `json:"route"`
	Group string `json:"group"`
	Local bool   `json:"local"`
}

type androidRules struct {
	available    map[string]bool
	Default      string                    `json:"default"`
	Apps         map[string]androidAppRule `json:"apps"`
	Groups       map[string]string         `json:"groups"`
	Unattributed bool                      `json:"unattributed"`
	Unknown      bool                      `json:"unknown"`
	Every        bool                      `json:"every"`
	IPs          map[string]string         `json:"ips"`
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

func (r *androidRules) explicitBlock(app androidAppRule, ip string) bool {
	return app.Route == "reject" || app.Route == "" && r.Groups[app.Group] == "reject" || ip == "reject"
}

func (r *androidRules) blocksActiveFlow(owner string, destination netip.Addr) bool {
	return r.explicitBlock(r.Apps[owner], r.IPs[destination.String()])
}

func (r *androidRules) choose(identity string, destination netip.AddrPort, domainRoute func() string, ask func(bool) string) string {
	app, listed := r.Apps[identity]
	group := r.Groups[app.Group]
	address := destination.Addr()
	ip := r.IPs[address.String()]
	if r.explicitBlock(app, ip) {
		return "reject"
	}

	local := isAndroidLocal(address)
	route := app.Route
	if route == "" && ip != "" {
		route = ip
	}
	if local && destination.Port() != 53 && app.Local && (app.Route == "" || r.usable(app.Route) != "reject") {
		route = "direct"
	}
	if route == "" && identity != "" && (!local || destination.Port() == 53) {
		route = domainRoute()
	}
	if route == "" {
		route = group
	}
	if route == "" && identity == "" {
		route = r.Default
	}

	dns := destination.Port() == 53
	every := !dns && identity != "" && r.Every
	request := every || !dns && identity == "" && r.Unattributed && ip == "" ||
		identity != "" && r.Unknown && !listed && route == ""
	if request {
		switch choice := ask(every); choice {
		case "":
			if identity != "" {
				return "reject"
			}
		case "configured":
			// Explicitly apply the configured route below.
		default:
			return r.usable(choice)
		}
	}
	return r.usable(route)
}
