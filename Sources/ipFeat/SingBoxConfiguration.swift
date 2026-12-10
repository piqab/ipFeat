import Foundation

enum SingBoxConfigurationGenerator {
    static let managedInboundTag = "ipfeat-tun"
    static let localDirectTag = "ipfeat-local-direct"
    private static let formerLocalStaticTag = "ipfeat-local-static"
    private static let localInterfaceTagPrefix = "ipfeat-lan-"
    static let updaterInboundTag = "ipfeat-updater"
    static let updaterPort = 38_999

    static func data(
        for configuration: RoutingConfiguration,
        localNetworks: [LocalIPv4Network] = []
    ) throws -> Data {
        try build(for: configuration, localNetworks: localNetworks, ancestorMatching: false).data
    }

    static func liveConfiguration(
        for configuration: RoutingConfiguration,
        localNetworks: [LocalIPv4Network] = []
    ) throws -> (base: Data, policy: Data) {
        let live = try build(for: configuration, localNetworks: localNetworks, ancestorMatching: true)
        var baseConfiguration = configuration
        baseConfiguration.applications = []
        baseConfiguration.commands = []
        baseConfiguration.savedProcessRoutes = []
        baseConfiguration.savedIPRoutes = []
        baseConfiguration.redirects = []
        baseConfiguration.domainRules = []
        baseConfiguration.webKitProfileID = nil
        baseConfiguration.webKitProxyEnabled = false
        let base = try build(for: baseConfiguration, localNetworks: localNetworks, ancestorMatching: false).data
        let enabledProcesses = configuration.savedProcessRoutes.filter(\.enabled)
        let sharedPaths = enabledProcesses.flatMap { executablePathAliases($0.executablePath) }
        let legacyCommandPaths = configuration.commands.filter { $0.enabled && $0.profileID != nil }
            .flatMap { executablePathAliases($0.executablePath) }
        let savedChildren = Dictionary(grouping: configuration.childCommandChoices, by: \.applicationID)
        func parent(_ id: UUID, name: String, patterns: [String], asks: Bool) -> [String: Any] {
            let paths = savedChildren[id, default: []].flatMap { executablePathAliases($0.executablePath) }
            return ["application_id": id.uuidString, "application_name": name, "process_path_regex": patterns,
                    "use_shared_routes": !asks, "saved_child_paths": Array(Set(paths)).sorted()]
        }
        let parents = configuration.applications.filter(\.enabled).map {
            parent($0.id, name: $0.name, patterns: exactExecutablePathPatterns($0.executablePath),
                   asks: $0.askChildCommands)
        } + enabledProcesses.map {
            parent($0.id, name: savedProcessDisplayName($0.executablePath),
                   patterns: processPathPatterns(for: $0), asks: $0.askChildCommands)
        }
        let savedProcessIDs = Set(enabledProcesses.map { $0.id.uuidString })
        let prompts = parents.filter { $0["use_shared_routes"] as? Bool == false }.map { parent -> [String: Any] in
            var legacy = parent
            let id = parent["application_id"] as? String ?? ""
            let savedPaths = parent["saved_child_paths"] as? [String] ?? []
            let legacyPaths = savedProcessIDs.contains(id) ? sharedPaths : sharedPaths + legacyCommandPaths
            legacy["exclude_process_paths"] = Array(Set(savedPaths + legacyPaths)).sorted()
            return legacy
        }
        let socketPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ipFeat/child-route.sock").path
        let knownAppPatterns = configuration.applications.filter(\.enabled).flatMap(processPathPatterns)
            + ((configuration.webKitProfileID != nil || configuration.webKitProxyEnabled)
                ? ["com\\.apple\\.WebKit\\.Networking"] : [])
        let knownCommandPaths = configuration.commands.flatMap { command -> [String] in
            let url = URL(fileURLWithPath: command.executablePath).standardizedFileURL
            return [url.path, url.resolvingSymlinksInPath().path]
        } + configuration.savedProcessRoutes.filter(\.enabled).flatMap { choice -> [String] in
            let url = URL(fileURLWithPath: choice.executablePath).standardizedFileURL
            return [url.path, url.resolvingSymlinksInPath().path]
        }
        let resolvedLocalPaths = configuration.applications.filter { $0.enabled && $0.routeSavedFromPrompt }
            .map(\.executablePath) + configuration.savedProcessRoutes.filter(\.enabled).map(\.executablePath)
        let resolvedPathAliases = resolvedLocalPaths.flatMap { path in
            let url = URL(fileURLWithPath: path).standardizedFileURL
            return [url.path, url.resolvingSymlinksInPath().path]
        }
        let enabledDomains = configuration.domainRules.filter(\.enabled)
        let localProfiles = Set(configuration.profiles.filter { $0.kind == .localNetwork }.map(\.id))
        let localApps = configuration.applications.filter { app in
            app.enabled && configuration.effectiveProfileID(groupID: app.groupID, profileID: app.profileID)
                .map(localProfiles.contains) == true
        }
        let localProcesses = enabledProcesses.filter {
            configuration.effectiveProfileID(groupID: $0.groupID, profileID: nil).map(localProfiles.contains) == true
        }
        let localPermissions = configuration.localNetworkPermissions
            + (localApps.map(\.executablePath) + localProcesses.map(\.executablePath)).map {
                LocalNetworkPermission(executablePath: $0)
            }
        let localPermissionRules: [[String: String]] = Array(Set(localPermissions)).sorted {
            ($0.parentID?.uuidString ?? "", $0.executablePath) < ($1.parentID?.uuidString ?? "", $1.executablePath)
        }.flatMap { permission in
            executablePathAliases(permission.executablePath).map {
                ["parent_id": permission.parentID?.uuidString ?? "", "process_path": $0]
            }
        }
        var nativeLocalPermissions: [[String: String]] = []
        func addNativeLocalPermission(_ path: String, parentID: String = "") {
            for alias in executablePathAliases(path) {
                nativeLocalPermissions.append(["parent_id": parentID, "process_path": alias])
            }
        }
        for app in configuration.applications where app.enabled && app.allowLocalNetwork {
            addNativeLocalPermission(app.executablePath)
        }
        for process in enabledProcesses where process.allowLocalNetwork {
            addNativeLocalPermission(process.executablePath)
        }
        for choice in configuration.childCommandChoices where choice.allowLocalNetwork == true {
            addNativeLocalPermission(choice.executablePath, parentID: choice.applicationID.uuidString)
        }
        var ipRoutes: [String: String] = [:]
        for entry in configuration.savedIPRoutes where entry.enabled
            && configuration.effectiveProfileID(groupID: entry.groupID, profileID: entry.profileID) != nil {
            switch configuration.effectiveRoute(for: entry) {
            case .outbound(let tag): ipRoutes[entry.address] = tag
            case .localOnly, .block: ipRoutes[entry.address] = "reject"
            }
        }
        let policy = try JSONSerialization.data(withJSONObject: ["rules": live.liveRules,
                                                                 "priority_block_count": live.priorityBlockCount,
                                                                 "pre_prompt_rule_count": live.prePromptRuleCount,
                                                                 "prompts": prompts,
                                                                 "child_scope_parents": parents,
                                                                 "shared_child_paths": Array(Set(sharedPaths)).sorted(),
                                                                 "shared_process_rules": live.sharedProcessRules,
                                                                 "child_rule_parents": live.childRuleParents,
                                                                 "socket_path": socketPath,
                                                                 "ask_unknown_processes": configuration.askUnknownProcesses,
                                                                 "prompt_local_connections": configuration.promptLocalIPv4Connections,
                                                                 "prompt_local_children": true,
                                                                 "control_unattributed_connections": configuration.controlUnattributedConnections,
                                                                 "prompt_every_connection": configuration.promptEveryConnection,
                                                                 "initial_prompt_required": !configuration.interceptionPromptConfigured,
                                                                 "unattributed_ip_routes": ipRoutes,
                                                                 "local_outbound": localDirectTag,
                                                                 "local_permissions": localPermissionRules,
                                                                 "native_local_permissions": nativeLocalPermissions,
                                                                 "local_networks": orderedLocalNetworks(localNetworks).map {
                                                                     ["prefix": $0.cidr, "outbound": $0.outboundTag]
                                                                 },
                                                                 "prompt_bypass_domains": enabledDomains.filter { !$0.normalizedPattern.hasPrefix("*.") }.map(\.normalizedPattern),
                                                                 "prompt_bypass_domain_suffixes": enabledDomains.filter { $0.normalizedPattern.hasPrefix("*.") }.map { String($0.normalizedPattern.dropFirst()) },
                                                                 "known_process_paths": Array(Set(knownCommandPaths)).sorted(),
                                                                 "resolved_local_paths": Array(Set(resolvedPathAliases)).sorted(),
                                                                 "known_process_path_regex": Array(Set(knownAppPatterns)).sorted()],
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        return (base, policy)
    }

    private static func build(
        for configuration: RoutingConfiguration,
        localNetworks: [LocalIPv4Network], ancestorMatching: Bool
    ) throws -> (data: Data, liveRules: [[String: Any]], priorityBlockCount: Int, prePromptRuleCount: Int,
                 sharedProcessRules: [Int], childRuleParents: [String: String]) {
        var root = try parseRoot(configuration.mainConfigurationJSON)
        if configuration.detailedNetworkLog {
            var logging = root["log"] as? [String: Any] ?? [:]
            logging["level"] = "debug"
            logging["timestamp"] = true
            logging["disabled"] = false
            logging.removeValue(forKey: "output")
            root["log"] = logging
        }
        let localRouteTag = localDirectTag
        let availableTags = try outboundTags(in: root)
        var dns = root["dns"] as? [String: Any] ?? [:]
        dns["strategy"] = "ipv4_only"
        root["dns"] = dns
        let enabledApps = configuration.applications.filter(\.enabled)
        let personalApps = try applicationRules(enabledApps.filter { $0.profileID != nil },
                                                configuration: configuration, availableTags: availableTags, localNetworks: localNetworks)
        let groupApps = try applicationRules(enabledApps.filter { $0.profileID == nil },
                                             configuration: configuration, availableTags: availableTags, localNetworks: localNetworks)
        let ipRules = try savedIPRules(configuration: configuration, availableTags: availableTags, localNetworks: localNetworks)

        var outbounds = root["outbounds"] as? [[String: Any]] ?? []
        outbounds.removeAll {
            let tag = ($0["tag"] as? String) ?? ""
            return tag == localDirectTag || tag == formerLocalStaticTag || tag.hasPrefix(localInterfaceTagPrefix)
        }
        let connectedNetworks = orderedLocalNetworks(localNetworks)
        outbounds.append(["type": "direct", "tag": localDirectTag])
        for interface in Set(connectedNetworks.map(\.interface)).sorted() {
            outbounds.append([
                "type": "direct", "tag": localInterfaceTagPrefix + interface,
                "bind_interface": interface
            ])
        }
        root["outbounds"] = outbounds

        var inbounds = root["inbounds"] as? [[String: Any]] ?? []
        // Imported configurations commonly contain their own TUN. ipFeat
        // owns the only system TUN, so replace every imported TUN while keeping
        // mixed/socks/http and other inbounds intact.
        inbounds.removeAll {
            ($0["type"] as? String) == "tun" || ($0["tag"] as? String) == managedInboundTag
                || (($0["tag"] as? String)?.hasPrefix("ipfeat-probe-") == true)
        }
        inbounds.insert([
            "type": "tun",
            "tag": managedInboundTag,
            "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
            "auto_route": true,
            "route_exclude_address": ["255.255.255.255/32"],
            "strict_route": true,
            "dns_mode": "hijack"
        ], at: 0)
        inbounds.append([
            "type": "socks", "tag": updaterInboundTag,
            "listen": "127.0.0.1", "listen_port": updaterPort
        ])
        root["inbounds"] = inbounds

        var route = root["route"] as? [String: Any] ?? [:]
        let originalRules = (route["rules"] as? [[String: Any]] ?? []).filter { rule in
            !(rule["inbound"] as? [String] ?? []).contains { $0.hasPrefix("ipfeat-probe-") }
        }
        let infrastructureRules = originalRules.filter {
            guard let action = $0["action"] as? String else { return false }
            return action == "hijack-dns" || action == "sniff"
        }
        let selectedDefault = configuration.defaultRoute ?? .outbound(
            (route["final"] as? String) ?? availableTags.sorted().first ?? ""
        )
        let directLocalByDefault: Bool
        let defaultRules: [[String: Any]]
        switch selectedDefault {
        case .outbound(let selectedTag):
            directLocalByDefault = true
            let tag = selectedTag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard availableTags.contains(tag) else { throw RoutingConfigurationError.unknownOutbound(tag) }
            defaultRules = [["inbound": [managedInboundTag], "action": "route", "outbound": tag]]
            route["final"] = tag
        case .localOnly:
            directLocalByDefault = false
            var dnsRules = dns["rules"] as? [[String: Any]] ?? []
            dnsRules.insert(["inbound": [managedInboundTag], "action": "reject"], at: 0)
            dns["rules"] = dnsRules
            root["dns"] = dns
            defaultRules = [
                ["inbound": [managedInboundTag], "ip_cidr": ["127.0.0.0/8"], "action": "route", "outbound": localRouteTag],
                ["inbound": [managedInboundTag], "action": "reject"]
            ]
        case .block:
            directLocalByDefault = false
            var dnsRules = dns["rules"] as? [[String: Any]] ?? []
            dnsRules.insert(["inbound": [managedInboundTag], "action": "reject"], at: 0)
            dns["rules"] = dnsRules
            root["dns"] = dns
            defaultRules = [["inbound": [managedInboundTag], "action": "reject"]]
        }
        let webKitRules = try webKitRules(configuration: configuration,
                                         availableTags: availableTags, localNetworks: connectedNetworks,
                                         localRouteTag: localRouteTag)
        let redirects = try redirectRules(
            configuration: configuration, enabledApps: enabledApps,
            localNetworks: connectedNetworks, localRouteTag: localRouteTag
        )
        let commandRules = try commandRules(
            configuration: configuration, availableTags: availableTags,
            localNetworks: connectedNetworks, localRouteTag: localRouteTag
        )
        let savedProcessRules = try savedProcessRules(
            configuration: configuration, availableTags: availableTags,
            localNetworks: connectedNetworks, localRouteTag: localRouteTag
        )
        let childRules = ancestorMatching
            ? try childCommandRules(configuration: configuration, availableTags: availableTags,
                                    localNetworks: connectedNetworks, localRouteTag: localRouteTag)
            : (routes: [], blocks: [])
        let privateIPv4 = localIPv4Ranges(localNetworks, allMulticast: true)
        let domainRules = try domainRouteRules(configuration.domainRules, availableTags: availableTags).map { rule -> [String: Any] in
            var domainMatch = rule
            domainMatch.removeValue(forKey: "action")
            domainMatch.removeValue(forKey: "outbound")
            return ["type": "logical", "mode": "and", "rules": [
                domainMatch,
                ["ip_cidr": privateIPv4, "invert": true]
            ], "action": "route", "outbound": (rule["outbound"] as? String) ?? ""]
        }
        let updaterOutbound = availableTags.contains("proxy")
            ? "proxy" : ((route["final"] as? String).flatMap { availableTags.contains($0) ? $0 : nil }
                ?? availableTags.sorted().first ?? "")
        let updaterRule: [[String: Any]] = [[
            "inbound": [updaterInboundTag], "action": "route", "outbound": updaterOutbound
        ]]
        let externalDNSRule: [String: Any] = [
            "type": "logical", "mode": "and",
            "rules": [["inbound": [managedInboundTag], "port": [53]],
                      ["ip_cidr": privateIPv4, "invert": true]],
            "action": "hijack-dns"
        ]
        let appBlocks = personalApps.blocks + groupApps.blocks
        var liveRules = ipRules.blocks + (ancestorMatching ? appBlocks.map(withAncestorMatching) : appBlocks)
        var sharedProcessIndexes: [Int] = []
        var childRuleParents: [String: String] = [:]
        func appendShared(_ rules: [[String: Any]]) {
            sharedProcessIndexes.append(contentsOf: liveRules.count..<(liveRules.count + rules.count))
            liveRules.append(contentsOf: rules)
        }
        func appendChild(_ rules: [ChildCommandRule]) {
            for rule in rules {
                childRuleParents[String(liveRules.count)] = rule.parentID.uuidString
                liveRules.append(rule.rule)
            }
        }
        appendShared(savedProcessRules.blocks)
        appendChild(childRules.blocks)
        let priorityBlockCount = liveRules.count
        liveRules.append(["ip_version": 6, "action": "reject"])
        liveRules.append(contentsOf: updaterRule)
        liveRules.append(contentsOf: ancestorMatching ? redirects.map(withAncestorMatching) : redirects)
        if !domainRules.isEmpty {
            liveRules.append(["ip_cidr": privateIPv4, "invert": true, "action": "sniff"])
            liveRules.append(contentsOf: domainRules)
        }
        let prePromptRuleCount = liveRules.count
        for layer in RoutingPriorityLayer.normalized(configuration.routingPriorityOrder) {
            switch layer {
            case .personalIP:
                liveRules.append(contentsOf: ipRules.personal)
            case .commands:
                appendChild(childRules.routes)
                appendShared(savedProcessRules.routes)
                appendShared(commandRules)
            case .personalApplication:
                liveRules.append(contentsOf: ancestorMatching ? personalApps.routes.map(withAncestorMatching) : personalApps.routes)
            case .ipGroup:
                liveRules.append(contentsOf: ipRules.group)
            case .applicationGroup:
                liveRules.append(contentsOf: ancestorMatching ? groupApps.routes.map(withAncestorMatching) : groupApps.routes)
            }
        }
        liveRules.append(externalDNSRule)
        if !domainRules.isEmpty {
            liveRules.append(["type": "logical", "mode": "and",
                              "rules": [["protocol": "dns"], ["ip_cidr": privateIPv4, "invert": true]],
                              "action": "hijack-dns"])
        }
        liveRules.append(contentsOf: webKitRules)
        if directLocalByDefault {
            liveRules.append(["inbound": [managedInboundTag], "ip_cidr": privateIPv4,
                              "action": "route", "outbound": localRouteTag])
        }
        var allRules = liveRules
        allRules.append(contentsOf: infrastructureRules)
        allRules.append(contentsOf: defaultRules)
        allRules.append(contentsOf: originalRules)
        route["rules"] = allRules
        route["find_process"] = true
        root["route"] = route

        let data = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return (data, liveRules, priorityBlockCount, prePromptRuleCount, sharedProcessIndexes, childRuleParents)
    }

    private static func orderedLocalNetworks(_ networks: [LocalIPv4Network]) -> [LocalIPv4Network] {
        Set(networks).sorted {
            if $0.prefixLength != $1.prefixLength { return $0.prefixLength > $1.prefixLength }
            if $0.networkAddress != $1.networkAddress { return $0.networkAddress < $1.networkAddress }
            return $0.interface < $1.interface
        }
    }

    private static func localIPv4Ranges(_ networks: [LocalIPv4Network], allMulticast: Bool) -> [String] {
        let builtIn = ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
                       "169.254.0.0/16", allMulticast ? "224.0.0.0/4" : "224.0.0.251/32"]
        return builtIn + Set(networks.map(\.cidr)).subtracting(builtIn).sorted()
    }

    private static func withAncestorMatching(_ rule: [String: Any]) -> [String: Any] {
        guard let patterns = rule["process_path_regex"] as? [String], !patterns.isEmpty else { return rule }
        let actionKeys: Set<String> = ["action", "outbound", "override_address", "override_port"]
        let conditions = rule.filter { !actionKeys.contains($0.key) }
        var ancestor = conditions
        ancestor.removeValue(forKey: "process_path_regex")
        ancestor["ancestor_process_path_regex"] = patterns
        var logical: [String: Any] = ["type": "logical", "mode": "or", "rules": [conditions, ancestor]]
        for key in actionKeys {
            if let value = rule[key] { logical[key] = value }
        }
        return logical
    }

    static func outboundTags(in json: String) throws -> [String] {
        try outboundTags(in: parseRoot(json)).sorted()
    }

    private static func webKitRules(
        configuration: RoutingConfiguration,
        availableTags: Set<String>,
        localNetworks: [LocalIPv4Network],
        localRouteTag: String
    ) throws -> [[String: Any]] {
        let profile: RoutingProfile
        if let id = configuration.webKitProfileID {
            guard let selected = configuration.profiles.first(where: { $0.id == id }) else {
                throw RoutingConfigurationError.missingProfile("WebKit")
            }
            profile = selected
        } else if configuration.webKitProxyEnabled {
            profile = configuration.profiles.first(where: { $0.kind == .outbound && $0.outboundTag == "proxy" })
                ?? RoutingProfile(name: "proxy", outboundTag: "proxy")
        } else {
            return []
        }
        let condition: [String: Any] = [
            "inbound": [managedInboundTag],
            "process_name": ["com.apple.WebKit.Networking"]
        ]
        func route(_ extra: [String: Any]) -> [String: Any] {
            condition.merging(extra) { _, new in new }
        }
        switch profile.kind {
        case .outbound:
            let tag = profile.outboundTag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard availableTags.contains(tag) else { throw RoutingConfigurationError.unknownOutbound(tag) }
            return [
                route(["ip_cidr": localIPv4Ranges(localNetworks, allMulticast: true),
                       "action": "route", "outbound": localRouteTag]),
                route(["action": "route", "outbound": tag])
            ]
        case .block:
            return [route(["action": "reject"])]
        case .localOnly:
            return [
                route(["ip_cidr": ["127.0.0.0/8"], "action": "route", "outbound": localRouteTag]),
                route(["action": "reject"])
            ]
        case .localNetwork:
            return [
                route(["ip_cidr": localIPv4Ranges(localNetworks, allMulticast: false),
                       "action": "route", "outbound": localRouteTag]),
                route(["action": "reject"])
            ]
        }
    }

    static func defaultRoute(for configuration: RoutingConfiguration) -> DefaultRoute {
        if let selected = configuration.defaultRoute { return selected }
        guard let root = try? parseRoot(configuration.mainConfigurationJSON) else { return .outbound("") }
        let final = (root["route"] as? [String: Any])?["final"] as? String
        let tags = (try? outboundTags(in: root)) ?? []
        return .outbound(final ?? tags.sorted().first ?? "")
    }

    static func domainRouteRules(_ entries: [DomainRouteRule], availableTags: Set<String>) throws -> [[String: Any]] {
        let enabled = entries.enumerated().filter { $0.element.enabled }
            .sorted { left, right in
                let leftLength = left.element.normalizedPattern.count
                let rightLength = right.element.normalizedPattern.count
                return leftLength == rightLength ? left.offset < right.offset : leftLength > rightLength
            }
        return try enabled.map { _, entry in
            guard availableTags.contains(entry.outboundTag) else {
                throw RoutingConfigurationError.unknownOutbound(entry.outboundTag)
            }
            var rule = try entry.matchFields()
            rule["action"] = "route"
            rule["outbound"] = entry.outboundTag
            return rule
        }
    }

    private static func redirectRules(
        configuration: RoutingConfiguration,
        enabledApps: [RoutedApplication],
        localNetworks: [LocalIPv4Network],
        localRouteTag: String
    ) throws -> [[String: Any]] {
        var rules: [[String: Any]] = []
        for redirect in configuration.redirects where redirect.enabled {
            guard let applicationID = redirect.applicationID,
                  let app = enabledApps.first(where: { $0.id == applicationID }) else { continue }
            let domain = redirect.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let target = redirect.targetAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !domain.isEmpty, !domain.contains("/"), !domain.contains(":"),
                  (1...65535).contains(redirect.sourcePort),
                  (1...65535).contains(redirect.targetPort),
                  isPrivateTarget(target) else {
                throw RoutingConfigurationError.invalidRedirect("проверьте домен, порты и локальный адрес для \(app.name)")
            }
            let processPatterns = processPathPatterns(for: app)
            rules.append(["process_path_regex": processPatterns, "action": "sniff"])
            rules.append([
                "process_path_regex": processPatterns, "domain": [domain],
                "port": [redirect.sourcePort], "network": "tcp",
                "action": "route", "outbound": localOutboundTag(for: target, networks: localNetworks,
                                                                  fallback: localRouteTag),
                "override_address": target, "override_port": redirect.targetPort
            ])
            rules.append([
                "process_path_regex": processPatterns, "domain": [domain],
                "port": [redirect.sourcePort], "network": "udp", "action": "reject"
            ])
        }
        return rules
    }

    private static func applicationRules(
        _ applications: [RoutedApplication], configuration: RoutingConfiguration, availableTags: Set<String>,
        localNetworks: [LocalIPv4Network]
    ) throws -> (routes: [[String: Any]], blocks: [[String: Any]]) {
        var byOutbound: [String: [RoutedApplication]] = [:]
        var localOnly: [RoutedApplication] = []
        var localNetwork: [RoutedApplication] = []
        var blocked: [RoutedApplication] = []
        for app in applications {
            guard !app.executablePath.isEmpty else { throw RoutingConfigurationError.noExecutable(app.name) }
            guard let profileID = effectiveProfileID(for: app, configuration: configuration) else { continue }
            guard let profile = configuration.profiles.first(where: { $0.id == profileID }) else {
                throw RoutingConfigurationError.missingProfile(app.name)
            }
            switch profile.kind {
            case .block: blocked.append(app)
            case .localOnly: localOnly.append(app)
            case .localNetwork: localNetwork.append(app)
            case .outbound:
                let tag = profile.outboundTag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !tag.isEmpty else { throw RoutingConfigurationError.missingOutbound(profile.name) }
                guard availableTags.contains(tag) else { throw RoutingConfigurationError.unknownOutbound(tag) }
                byOutbound[tag, default: []].append(app)
            }
        }
        var routes = localAccessRules(localOnlyApps: localOnly, localNetworkApps: localNetwork,
                                      additionalLocalApps: byOutbound.values.flatMap { $0 },
                                      localNetworks: localNetworks, localRouteTag: localDirectTag)
        for tag in byOutbound.keys.sorted() {
            routes.append(["process_path_regex": byOutbound[tag, default: []].flatMap(processPathPatterns).sorted(),
                           "action": "route", "outbound": tag])
        }
        let blocks: [[String: Any]] = blocked.isEmpty ? [] : [
            ["process_path_regex": blocked.flatMap(processPathPatterns).sorted(), "action": "reject"]
        ]
        return (routes, blocks)
    }

    private static func savedIPRules(
        configuration: RoutingConfiguration, availableTags: Set<String>, localNetworks: [LocalIPv4Network]
    ) throws -> (blocks: [[String: Any]], personal: [[String: Any]], group: [[String: Any]]) {
        var blocks: [[String: Any]] = []
        var personal: [[String: Any]] = []
        var group: [[String: Any]] = []
        for entry in configuration.savedIPRoutes where entry.enabled {
            guard let id = configuration.effectiveProfileID(groupID: entry.groupID, profileID: entry.profileID) else { continue }
            guard SavedIPRoute.isIPv4(entry.address),
                  let profile = configuration.profiles.first(where: { $0.id == id }) else {
                throw RoutingConfigurationError.missingProfile(entry.address)
            }
            let match: [String: Any] = ["inbound": [managedInboundTag], "ip_cidr": [entry.address + "/32"]]
            let rules: [[String: Any]]
            switch profile.kind {
            case .block:
                blocks.append(match.merging(["action": "reject"]) { _, value in value })
                continue
            case .outbound:
                let tag = profile.outboundTag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard availableTags.contains(tag) else { throw RoutingConfigurationError.unknownOutbound(tag) }
                rules = [match.merging(["action": "route", "outbound": tag]) { _, value in value }]
            case .localOnly, .localNetwork:
                let allowed = profile.kind == .localOnly
                    ? ["127.0.0.0/8"]
                    : localIPv4Ranges(localNetworks, allMulticast: true)
                rules = [
                    ["type": "logical", "mode": "and", "rules": [match, ["ip_cidr": allowed]],
                     "action": "route", "outbound": localDirectTag],
                    match.merging(["action": "reject"]) { _, value in value }
                ]
            }
            if entry.profileID == nil { group.append(contentsOf: rules) }
            else { personal.append(contentsOf: rules) }
        }
        return (blocks, personal, group)
    }

    private static func localAccessRules(
        localOnlyApps: [RoutedApplication],
        localNetworkApps: [RoutedApplication],
        additionalLocalApps: [RoutedApplication],
        localNetworks: [LocalIPv4Network],
        localRouteTag: String
    ) -> [[String: Any]] {
        var rules: [[String: Any]] = []
        func patterns(_ apps: [RoutedApplication]) -> [String] {
            apps.flatMap(processPathPatterns).sorted()
        }
        if !additionalLocalApps.isEmpty {
            rules.append([
                "process_path_regex": patterns(additionalLocalApps),
                "ip_cidr": localIPv4Ranges(localNetworks, allMulticast: false),
                "action": "route", "outbound": localRouteTag
            ])
        }
        if !localOnlyApps.isEmpty {
            rules.append(["process_path_regex": patterns(localOnlyApps), "ip_cidr": ["127.0.0.0/8", "::1/128"], "action": "route", "outbound": localRouteTag])
            rules.append(["process_path_regex": patterns(localOnlyApps), "action": "reject"])
        }
        if !localNetworkApps.isEmpty {
            rules.append([
                "process_path_regex": patterns(localNetworkApps),
                "ip_cidr": localIPv4Ranges(localNetworks, allMulticast: false) + ["::1/128", "fc00::/7", "fe80::/10", "ff02::fb/128"],
                "action": "route", "outbound": localRouteTag
            ])
            rules.append(["process_path_regex": patterns(localNetworkApps), "action": "reject"])
        }
        return rules
    }

    private static func savedProcessRules(
        configuration: RoutingConfiguration,
        availableTags: Set<String>,
        localNetworks: [LocalIPv4Network],
        localRouteTag: String
    ) throws -> (routes: [[String: Any]], blocks: [[String: Any]]) {
        var rules: [[String: Any]] = []
        var blocks: [[String: Any]] = []
        let privateIPv4 = localIPv4Ranges(localNetworks, allMulticast: false)
        for choice in configuration.savedProcessRoutes where choice.enabled {
            let url = URL(fileURLWithPath: choice.executablePath).standardizedFileURL
            guard url.path.hasPrefix("/"), !url.path.contains("\n") else {
                throw RoutingConfigurationError.noExecutable(choice.executablePath)
            }
            let paths = Array(Set([url.path, url.resolvingSymlinksInPath().path])).sorted()
            let process: [String: Any] = ["process_path": paths]
            var route = choice.route
            var localNetworkOnly = false
            var allowPrivateIPv4 = choice.allowLocalNetwork
            if let groupID = choice.groupID,
               let group = configuration.groups.first(where: { $0.id == groupID }),
               !group.usesIndividualRoutes {
                if let profileID = group.profileID,
                   let profile = configuration.profiles.first(where: { $0.id == profileID }) {
                    switch profile.kind {
                    case .outbound:
                        route = .outbound(profile.outboundTag)
                        allowPrivateIPv4 = choice.allowLocalNetwork
                    case .block:
                        route = .block
                        allowPrivateIPv4 = false
                    case .localOnly:
                        route = .localOnly
                        allowPrivateIPv4 = false
                    case .localNetwork:
                        localNetworkOnly = true
                        allowPrivateIPv4 = true
                    }
                } else {
                    if choice.allowLocalNetwork {
                        rules.append(process.merging(["ip_cidr": privateIPv4, "action": "route",
                                                      "outbound": localRouteTag]) { _, new in new })
                    }
                    continue
                }
            }
            if localNetworkOnly {
                allowPrivateIPv4 = true
            } else {
                switch route {
                case .outbound: allowPrivateIPv4 = true
                case .localOnly, .block: allowPrivateIPv4 = false
                }
            }
            if allowPrivateIPv4 {
                rules.append(process.merging(["ip_cidr": privateIPv4, "action": "route",
                                              "outbound": localRouteTag]) { _, new in new })
            }
            if localNetworkOnly {
                rules.append(process.merging(["action": "reject"]) { _, new in new })
                continue
            }
            switch route {
            case .outbound(let tag):
                guard availableTags.contains(tag) || tag == localRouteTag else {
                    throw RoutingConfigurationError.unknownOutbound(tag)
                }
                rules.append(process.merging(["action": "route", "outbound": tag]) { _, new in new })
            case .localOnly:
                rules.append(process.merging(["ip_cidr": ["127.0.0.0/8"], "action": "route",
                                              "outbound": localRouteTag]) { _, new in new })
                rules.append(process.merging(["action": "reject"]) { _, new in new })
            case .block:
                blocks.append(process.merging(["action": "reject"]) { _, new in new })
            }
        }
        return (rules, blocks)
    }

    private static func commandRules(
        configuration: RoutingConfiguration,
        availableTags: Set<String>,
        localNetworks: [LocalIPv4Network],
        localRouteTag: String
    ) throws -> [[String: Any]] {
        var rules: [[String: Any]] = []
        let privateIPv4 = localIPv4Ranges(localNetworks, allMulticast: false)
        for command in configuration.commands where command.enabled {
            guard command.executablePath.hasPrefix("/"), !command.executablePath.contains(".app/") else {
                throw RoutingConfigurationError.noExecutable(command.name)
            }
            let url = URL(fileURLWithPath: command.executablePath).standardizedFileURL
            let paths = Array(Set([url.path, url.resolvingSymlinksInPath().path])).sorted()
            let process: [String: Any] = ["process_path": paths]
            let profile: RoutingProfile?
            if let profileID = command.profileID {
                guard let selected = configuration.profiles.first(where: { $0.id == profileID }) else {
                    throw RoutingConfigurationError.missingProfile(command.name)
                }
                profile = selected
            } else {
                profile = nil
            }
            guard let profile else { continue }
            if profile.kind == .localNetwork || profile.kind == .outbound {
                for network in localNetworks {
                    rules.append(process.merging([
                        "ip_cidr": [network.cidr], "action": "route", "outbound": network.outboundTag
                    ]) { _, new in new })
                }
                rules.append(process.merging([
                    "ip_cidr": privateIPv4, "action": "route", "outbound": localRouteTag
                ]) { _, new in new })
            }
            switch profile.kind {
            case .outbound:
                let tag = profile.outboundTag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard availableTags.contains(tag) else { throw RoutingConfigurationError.unknownOutbound(tag) }
                rules.append(process.merging(["action": "route", "outbound": tag]) { _, new in new })
            case .localOnly:
                if !command.allowLocalNetwork {
                    rules.append(process.merging([
                        "ip_cidr": ["127.0.0.0/8"], "action": "route", "outbound": localRouteTag
                    ]) { _, new in new })
                }
                rules.append(process.merging(["action": "reject"]) { _, new in new })
            case .localNetwork:
                rules.append(process.merging(["action": "reject"]) { _, new in new })
            case .block:
                rules.append(process.merging(["action": "reject"]) { _, new in new })
            }
        }
        return rules
    }

    private typealias ChildCommandRule = (parentID: UUID, rule: [String: Any])

    private static func childCommandRules(
        configuration: RoutingConfiguration,
        availableTags: Set<String>,
        localNetworks: [LocalIPv4Network],
        localRouteTag: String
    ) throws -> (routes: [ChildCommandRule], blocks: [ChildCommandRule]) {
        var rules: [ChildCommandRule] = []
        var blocks: [ChildCommandRule] = []
        let privateIPv4 = localIPv4Ranges(localNetworks, allMulticast: false)
        for choice in configuration.childCommandChoices {
            let app = configuration.applications.first(where: {
                $0.id == choice.applicationID && $0.enabled
            })
            let saved = configuration.savedProcessRoutes.first(where: {
                $0.id == choice.applicationID && $0.enabled
            })
            guard app != nil || saved != nil else { continue }
            let condition: [String: Any] = ["process_path": executablePathAliases(choice.executablePath),
                                            "ancestor_process_path_regex": app.map(processPathPatterns(for:)) ?? saved.map(processPathPatterns(for:)) ?? []]
            func childRule(_ action: [String: Any]) -> ChildCommandRule {
                (parentID: choice.applicationID, rule: condition.merging(action) { _, value in value })
            }
            let directLocal: Bool
            switch choice.route {
            case .outbound: directLocal = true
            case .localOnly, .block: directLocal = false
            }
            if directLocal {
                rules.append(childRule(["ip_cidr": privateIPv4, "action": "route",
                                                "outbound": localRouteTag]))
            }
            switch choice.route {
            case .outbound(let tag):
                guard availableTags.contains(tag) || tag == localRouteTag else {
                    throw RoutingConfigurationError.unknownOutbound(tag)
                }
                rules.append(childRule(["action": "route", "outbound": tag]))
            case .localOnly:
                rules.append(childRule(["ip_cidr": ["127.0.0.0/8"], "action": "route",
                                                "outbound": localRouteTag]))
                rules.append(childRule(["action": "reject"]))
            case .block:
                blocks.append(childRule(["action": "reject"]))
            }
        }
        return (rules, blocks)
    }

    private static func localOutboundTag(
        for target: String, networks: [LocalIPv4Network], fallback: String
    ) -> String {
        let parts = target.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return fallback }
        let address = parts.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return networks.first(where: { $0.contains(address) })?.outboundTag ?? fallback
    }

    private static func processPathPatterns(for app: RoutedApplication) -> [String] {
        let bundleURL = URL(fileURLWithPath: app.bundlePath).standardizedFileURL
        let bundlePaths = Set([bundleURL.path, bundleURL.resolvingSymlinksInPath().path])
        var patterns = bundlePaths.map {
            "^" + NSRegularExpression.escapedPattern(for: $0) + "/.+$"
        }
        if !bundlePaths.contains(where: { app.executablePath.hasPrefix($0 + "/") }) {
            patterns.append("^" + NSRegularExpression.escapedPattern(for: app.executablePath) + "$")
        }
        return Array(Set(patterns)).sorted()
    }

    private static func processPathPatterns(for route: SavedProcessRoute) -> [String] {
        exactExecutablePathPatterns(route.executablePath)
    }

    private static func exactExecutablePathPatterns(_ path: String) -> [String] {
        executablePathAliases(path).map {
            "^" + NSRegularExpression.escapedPattern(for: $0) + "$"
        }
    }

    private static func savedProcessDisplayName(_ path: String) -> String {
        let executable = URL(fileURLWithPath: path).standardizedFileURL
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let directory = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              directory.pathExtension == "app", let bundle = Bundle(url: directory),
              bundle.executableURL?.resolvingSymlinksInPath() == executable.resolvingSymlinksInPath() else {
            return executable.lastPathComponent
        }
        return (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? directory.deletingPathExtension().lastPathComponent
    }

    private static func executablePathAliases(_ path: String) -> [String] {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return Array(Set([url.path, url.resolvingSymlinksInPath().path])).sorted()
    }

    private static func isPrivateTarget(_ value: String) -> Bool {
        if value == "::1" || value.lowercased().hasPrefix("fc") || value.lowercased().hasPrefix("fd") || value.lowercased().hasPrefix("fe8") { return true }
        let parts = value.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 127 || parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 169 && parts[1] == 254)
    }

    static func effectiveProfileID(for app: RoutedApplication, configuration: RoutingConfiguration) -> UUID? {
        configuration.effectiveProfileID(groupID: app.groupID, profileID: app.profileID)
    }

    private static func parseRoot(_ json: String) throws -> [String: Any] {
        guard let data = json.data(using: .utf8) else {
            throw RoutingConfigurationError.invalidMainConfiguration("текст не является UTF-8")
        }
        do {
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw RoutingConfigurationError.invalidMainConfiguration("корнем должен быть JSON-объект")
            }
            return root
        } catch let error as RoutingConfigurationError {
            throw error
        } catch {
            throw RoutingConfigurationError.invalidMainConfiguration(error.localizedDescription)
        }
    }

    private static func outboundTags(in root: [String: Any]) throws -> Set<String> {
        guard let outbounds = root["outbounds"] as? [[String: Any]], !outbounds.isEmpty else {
            throw RoutingConfigurationError.invalidMainConfiguration("добавьте массив outbounds")
        }
        let tags = outbounds.compactMap { $0["tag"] as? String }.filter { !$0.isEmpty }
        guard tags.count == outbounds.count else {
            throw RoutingConfigurationError.invalidMainConfiguration("каждому outbound нужен уникальный tag")
        }
        guard Set(tags).count == tags.count else {
            throw RoutingConfigurationError.invalidMainConfiguration("теги outbound не должны повторяться")
        }
        return Set(tags)
    }
}
