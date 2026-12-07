import Foundation
import XCTest
@testable import ipFeat

final class SingBoxConfigurationTests: XCTestCase {
    func testChangingDefaultOutboundPreservesConfiguredDNS() throws {
        for tag in ["direct", "proxy-us"] {
            let configuration = RoutingConfiguration(mainConfigurationJSON: mainConfiguration, defaultRoute: .outbound(tag))
            let live = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
            let base = try XCTUnwrap(JSONSerialization.jsonObject(with: live.base) as? [String: Any])
            let dns = try XCTUnwrap(base["dns"] as? [String: Any])
            let servers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
            XCTAssertEqual(servers.count, 1)
            XCTAssertEqual(servers.first?["tag"] as? String, "dns-default")
            XCTAssertEqual(servers.first?["type"] as? String, "local")
            XCTAssertNil(servers.first?["detour"])
            XCTAssertEqual(dns["final"] as? String, "dns-default")
            let route = try XCTUnwrap(base["route"] as? [String: Any])
            XCTAssertEqual(route["final"] as? String, tag)
            XCTAssertEqual(route["default_domain_resolver"] as? String, "dns-default")
        }
    }

    func testRestrictedDefaultRejectsTunDNS() throws {
        for route in [DefaultRoute.block, .localOnly] {
            let configuration = RoutingConfiguration(mainConfigurationJSON: mainConfiguration, defaultRoute: route)
            let live = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
            let base = try XCTUnwrap(JSONSerialization.jsonObject(with: live.base) as? [String: Any])
            let dns = try XCTUnwrap(base["dns"] as? [String: Any])
            let rules = try XCTUnwrap(dns["rules"] as? [[String: Any]])
            XCTAssertEqual(rules.first?["inbound"] as? [String], ["ipfeat-tun"])
            XCTAssertEqual(rules.first?["action"] as? String, "reject")
        }
    }

    @MainActor
    func testPromptChoiceOverridesFormerGroupAndEnablesLocalAccess() throws {
        let groupProfile = RoutingProfile(name: "Group", outboundTag: "proxy-de")
        let group = RoutingGroup(name: "Shared", profileID: groupProfile.id)
        let path = "/usr/bin/curl"
        var configuration = RoutingConfiguration(profiles: [groupProfile], groups: [group], mainConfigurationJSON: mainConfiguration)
        configuration.ensureSavedProcessGroup()
        configuration.savedProcessRoutes = [SavedProcessRoute(executablePath: path, route: .outbound("proxy-de"), groupID: group.id, allowLocalNetwork: false)]
        XCTAssertTrue(RoutingStore.updateExistingPromptProcess(in: &configuration, path: path, route: .outbound("proxy-us"), allowLocalNetwork: true))
        let policy = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration).policy
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: policy) as? [String: Any])
        let rules = try XCTUnwrap(document["rules"] as? [[String: Any]])
        let matching = rules.filter { ($0["process_path"] as? [String])?.contains(path) == true }
        XCTAssertTrue(matching.contains { ($0["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true && ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        XCTAssertTrue(matching.contains { $0["ip_cidr"] == nil && ($0["outbound"] as? String) == "proxy-us" })
        XCTAssertFalse(matching.contains { ($0["outbound"] as? String) == "proxy-de" })
    }

    func testRouteChoiceShowsProfileNameWhileKeepingOutboundTag() {
        let profile = RoutingProfile(name: "Private route", outboundTag: "server-123")
        let configuration = RoutingConfiguration(profiles: [profile])
        XCTAssertEqual(configuration.outboundDisplayName(for: "server-123"), "Private route")
        XCTAssertEqual(configuration.outboundDisplayName(for: "direct"), "direct")
        XCTAssertEqual(profile.outboundTag, "server-123")
    }

    func testSavedPromptRoutePersistsAndFollowsGroupWithoutRestartingTun() throws {
        let profile = RoutingProfile(name: "Proxy", outboundTag: "proxy-de")
        let group = RoutingGroup(name: "Browsers", profileID: profile.id)
        let choice = SavedProcessRoute(executablePath: "/opt/homebrew/bin/brew", route: .outbound("proxy-us"))
        var before = RoutingConfiguration(profiles: [profile], groups: [group],
                                          mainConfigurationJSON: mainConfiguration)
        let base = try SingBoxConfigurationGenerator.liveConfiguration(for: before).base
        before.savedProcessRoutes = [choice]
        let restored = try JSONDecoder().decode(RoutingConfiguration.self,
                                                from: JSONEncoder().encode(before))
        XCTAssertEqual(restored.savedProcessRoutes, [choice])
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: restored)
        XCTAssertEqual(base, live.base)
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: live.policy) as? [String: Any])
        XCTAssertTrue((policy["known_process_paths"] as? [String] ?? []).contains(choice.executablePath))
        let rules = try XCTUnwrap(policy["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains { ($0["process_path"] as? [String])?.contains(choice.executablePath) == true
            && ($0["outbound"] as? String) == "proxy-us" && $0["ip_cidr"] == nil })
        before.savedProcessRoutes[0].groupID = group.id
        let grouped = try SingBoxConfigurationGenerator.liveConfiguration(for: before)
        let groupedPolicy = try XCTUnwrap(JSONSerialization.jsonObject(with: grouped.policy) as? [String: Any])
        let groupedRules = try XCTUnwrap(groupedPolicy["rules"] as? [[String: Any]])
        XCTAssertTrue(groupedRules.contains { ($0["process_path"] as? [String])?.contains(choice.executablePath) == true
            && ($0["outbound"] as? String) == "proxy-de" && $0["ip_cidr"] == nil })
        XCTAssertEqual(base, grouped.base)
        before.savedProcessRoutes[0].route = .localOnly
        before.groups[0].profileID = RoutingProfile.localNetwork.id
        before.profiles.append(.localNetwork)
        let localPolicy = try SingBoxConfigurationGenerator.liveConfiguration(for: before).policy
        let localDocument = try XCTUnwrap(JSONSerialization.jsonObject(with: localPolicy) as? [String: Any])
        let localRules = try XCTUnwrap(localDocument["rules"] as? [[String: Any]])
        XCTAssertTrue(localRules.contains { ($0["process_path"] as? [String])?.contains(choice.executablePath) == true
            && ($0["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true
            && ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        if let binary = ProcessInfo.processInfo.environment["IPFEAT_PATCHED_SING_BOX"] {
            let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-saved-base-\(UUID()).json")
            let policyURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-saved-policy-\(UUID()).json")
            defer {
                try? FileManager.default.removeItem(at: baseURL)
                try? FileManager.default.removeItem(at: policyURL)
            }
            try grouped.base.write(to: baseURL)
            try grouped.policy.write(to: policyURL)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["check", "-c", baseURL.path, "--ipfeat-policy", policyURL.path]
            let output = Pipe()
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0,
                           String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
    }

    func testDisabledSavedPromptRouteDoesNotSuppressPrompt() throws {
        var configuration = RoutingConfiguration(mainConfigurationJSON: mainConfiguration)
        configuration.savedProcessRoutes = [SavedProcessRoute(
            executablePath: "/usr/bin/curl", route: .outbound("proxy-us"), enabled: false
        )]
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: live.policy) as? [String: Any])
        XCTAssertFalse((policy["known_process_paths"] as? [String] ?? []).contains("/usr/bin/curl"))
        let rules = try XCTUnwrap(policy["rules"] as? [[String: Any]])
        XCTAssertFalse(rules.contains { ($0["process_path"] as? [String])?.contains("/usr/bin/curl") == true })
    }

    func testSavedIPRoutesFollowGroupAndDefaultProfiles() throws {
        let proxy = RoutingProfile(name: "Proxy", outboundTag: "proxy-de")
        let group = RoutingGroup(id: UUID(), name: "Common", profileID: proxy.id)
        var configuration = RoutingConfiguration(profiles: [proxy, .block], groups: [group],
                                                  mainConfigurationJSON: mainConfiguration,
                                                  defaultRoute: .outbound("proxy-us"))
        configuration.savedIPRoutes = [
            SavedIPRoute(address: "192.0.2.11", groupID: group.id, profileID: RoutingProfile.block.id),
            SavedIPRoute(address: "192.0.2.12"),
            SavedIPRoute(address: "192.0.2.13", profileID: RoutingProfile.block.id),
            SavedIPRoute(address: "192.0.2.14", enabled: false)
        ]
        configuration.ensureSavedProcessGroup()
        let policy = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration).policy
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: policy) as? [String: Any])
        XCTAssertEqual(document["unattributed_ip_routes"] as? [String: String],
                       ["192.0.2.11": "reject", "192.0.2.13": "reject"])
    }

    func testChildScopesDescribeSharedAndParentRoutesSeparately() throws {
        var personal = application(name: "iTerm", profileID: nil)
        personal.askChildCommands = true
        let shared = application(name: "Qwen", profileID: nil)
        var configuration = RoutingConfiguration(applications: [personal, shared], mainConfigurationJSON: mainConfiguration)
        configuration.savedProcessRoutes = [SavedProcessRoute(executablePath: "/usr/bin/curl", route: .outbound("proxy-us"))]
        configuration.childCommandChoices = [ChildCommandChoice(applicationID: personal.id,
                                                                executablePath: "/usr/bin/ssh", route: .block)]
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: live.policy) as? [String: Any])
        let parents = try XCTUnwrap(document["child_scope_parents"] as? [[String: Any]])
        let personalParent = try XCTUnwrap(parents.first { $0["application_id"] as? String == personal.id.uuidString })
        let sharedParent = try XCTUnwrap(parents.first { $0["application_id"] as? String == shared.id.uuidString })
        XCTAssertEqual(personalParent["use_shared_routes"] as? Bool, false)
        XCTAssertEqual(sharedParent["use_shared_routes"] as? Bool, true)
        XCTAssertEqual(personalParent["saved_child_paths"] as? [String], ["/usr/bin/ssh"])
        XCTAssertEqual(document["shared_child_paths"] as? [String], ["/usr/bin/curl"])
        let rules = try XCTUnwrap(document["rules"] as? [[String: Any]])
        let sharedIndexes = try XCTUnwrap(document["shared_process_rules"] as? [Int])
        XCTAssertTrue(sharedIndexes.contains { (rules[$0]["process_path"] as? [String])?.contains("/usr/bin/curl") == true })
        let owner = try XCTUnwrap((document["child_rule_parents"] as? [String: String])?["0"])
        XCTAssertEqual(owner, personal.id.uuidString)
        XCTAssertEqual(rules[0]["action"] as? String, "reject")
    }

    func testIPAndApplicationPriorityBlocksAndRoutes() throws {
        let personal = RoutingProfile(name: "Personal", outboundTag: "proxy-us")
        let inherited = RoutingProfile(name: "Inherited", outboundTag: "proxy-de")
        let group = RoutingGroup(name: "Shared", profileID: inherited.id)
        let blocked = application(name: "Blocked", groupID: group.id, profileID: RoutingProfile.block.id)
        let browser = application(name: "Browser", groupID: group.id, profileID: personal.id)
        let mail = application(name: "Mail", groupID: group.id, profileID: nil)
        var config = RoutingConfiguration(profiles: [personal, inherited, .block], groups: [group],
                                          applications: [blocked, browser, mail], mainConfigurationJSON: mainConfiguration)
        config.savedIPRoutes = [
            SavedIPRoute(address: "192.0.2.1", groupID: group.id, profileID: RoutingProfile.block.id),
            SavedIPRoute(address: "192.0.2.2", groupID: group.id, profileID: personal.id),
            SavedIPRoute(address: "192.0.2.3", groupID: group.id)
        ]
        let policy = try SingBoxConfigurationGenerator.liveConfiguration(for: config).policy
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: policy) as? [String: Any])
        XCTAssertEqual(document["priority_block_count"] as? Int, 2)
        let rules = try XCTUnwrap((root(for: config)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertEqual(rules[0]["ip_cidr"] as? [String], ["192.0.2.1/32"])
        XCTAssertEqual(rules[0]["action"] as? String, "reject")
        XCTAssertTrue(matches(blocked.executablePath, rule: rules[1]))
        XCTAssertEqual(rules[1]["action"] as? String, "reject")
        let personalIP = try XCTUnwrap(rules.firstIndex { ($0["ip_cidr"] as? [String]) == ["192.0.2.2/32"] })
        let personalApp = try XCTUnwrap(rules.firstIndex { matches(browser.executablePath, rule: $0) && $0["ip_cidr"] == nil })
        let groupIP = try XCTUnwrap(rules.firstIndex { ($0["ip_cidr"] as? [String]) == ["192.0.2.3/32"] })
        let groupApp = try XCTUnwrap(rules.firstIndex { matches(mail.executablePath, rule: $0) && $0["ip_cidr"] == nil })
        XCTAssertLessThan(personalIP, personalApp)
        XCTAssertLessThan(personalApp, groupIP)
        XCTAssertLessThan(groupIP, groupApp)
    }

    func testReorderedPriorityChangesLiveRulesWithoutChangingBaseOrBlocks() throws {
        let personal = RoutingProfile(name: "Personal", outboundTag: "proxy-us")
        let groupProfile = RoutingProfile(name: "Group", outboundTag: "proxy-de")
        let group = RoutingGroup(name: "Shared", profileID: groupProfile.id)
        var browser = application(name: "Browser", profileID: personal.id)
        browser.askChildCommands = true
        var configuration = RoutingConfiguration(
            profiles: [personal, groupProfile, .block], groups: [group],
            applications: [browser, application(name: "Mail", groupID: group.id, profileID: nil)],
            mainConfigurationJSON: mainConfiguration
        )
        configuration.domainRules = [DomainRouteRule(pattern: "example.com", outboundTag: "proxy-us")]
        configuration.savedIPRoutes = [
            SavedIPRoute(address: "192.0.2.1", profileID: RoutingProfile.block.id),
            SavedIPRoute(address: "192.0.2.2", profileID: personal.id),
            SavedIPRoute(address: "192.0.2.3", groupID: group.id)
        ]
        configuration.childCommandChoices = [
            ChildCommandChoice(applicationID: browser.id, executablePath: "/usr/bin/ssh", route: .outbound("proxy-us"))
        ]
        configuration.savedProcessRoutes = [SavedProcessRoute(executablePath: "/usr/bin/curl", route: .outbound("proxy-us"))]
        let before = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
        configuration.routingPriorityOrder.reverse()
        let after = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
        XCTAssertEqual(before.base, after.base)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: after.policy) as? [String: Any])
        let rules = try XCTUnwrap(document["rules"] as? [[String: Any]])
        let prePrompt = try XCTUnwrap(document["pre_prompt_rule_count"] as? Int)
        XCTAssertEqual(document["priority_block_count"] as? Int, 1)
        XCTAssertEqual(rules[0]["ip_cidr"] as? [String], ["192.0.2.1/32"])
        XCTAssertLessThan(
            try XCTUnwrap(rules.firstIndex { ($0["rules"] as? [[String: Any]])?.first?["domain"] as? [String] == ["example.com"] }),
            prePrompt
        )
        let groupApp = try XCTUnwrap(rules.firstIndex { $0["type"] as? String == "logical" && $0["outbound"] as? String == "proxy-de" })
        let groupIP = try XCTUnwrap(rules.firstIndex { ($0["ip_cidr"] as? [String]) == ["192.0.2.3/32"] })
        let personalIP = try XCTUnwrap(rules.firstIndex { ($0["ip_cidr"] as? [String]) == ["192.0.2.2/32"] })
        let childRules = try XCTUnwrap(document["child_rule_parents"] as? [String: String])
        let childIndex = try XCTUnwrap(childRules.keys.first.flatMap(Int.init))
        let sharedRules = try XCTUnwrap(document["shared_process_rules"] as? [Int])
        XCTAssertEqual(childRules[String(childIndex)], browser.id.uuidString)
        XCTAssertTrue(sharedRules.contains { ($0 >= childIndex) && $0 < personalIP
            && (rules[$0]["process_path"] as? [String])?.contains("/usr/bin/curl") == true })
        XCTAssertGreaterThanOrEqual(groupApp, prePrompt)
        XCTAssertLessThan(groupApp, groupIP)
        XCTAssertLessThan(groupIP, childIndex)
        XCTAssertLessThan(childIndex, personalIP)
    }

    func testRoutingPriorityOrderSurvivesBackupAndLoadsOlderSettings() throws {
        let decoder = JSONDecoder()
        let old = try decoder.decode(RoutingConfiguration.self, from: Data("{}".utf8))
        XCTAssertEqual(old.routingPriorityOrder, RoutingPriorityLayer.allCases)
        let restored = try decoder.decode(RoutingConfiguration.self, from: Data(
            #"{"routingPriorityOrder":["ipGroup","ipGroup","unknownLayer","personalIP"]}"#.utf8
        ))
        XCTAssertEqual(restored.routingPriorityOrder, [.ipGroup, .personalIP, .commands, .personalApplication, .applicationGroup])
        let backup = ConfigurationBackup(routing: restored, launchAtLogin: false, configurationHistory: [])
        let exported = try JSONEncoder().encode(backup)
        XCTAssertEqual(try decoder.decode(ConfigurationBackup.self, from: exported).routing.routingPriorityOrder,
                       restored.routingPriorityOrder)
    }

    func testLivePolicyChangesWithoutChangingBaseConfiguration() throws {
        let profile = RoutingProfile(name: "Proxy", outboundTag: "proxy-de")
        var app = application(name: "iTerm", profileID: profile.id)
        app.askChildCommands = true
        let before = RoutingConfiguration(profiles: [profile], mainConfigurationJSON: mainConfiguration)
        var after = before
        after.applications = [app]
        after.childCommandChoices = [ChildCommandChoice(applicationID: app.id,
                                                        executablePath: "/usr/bin/ssh",
                                                        route: .outbound("proxy-us"))]
        let original = try SingBoxConfigurationGenerator.liveConfiguration(for: before)
        let changed = try SingBoxConfigurationGenerator.liveConfiguration(for: after)
        XCTAssertEqual(original.base, changed.base, "Application edits must not restart the TUN")
        XCTAssertNotEqual(original.policy, changed.policy)
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: changed.policy) as? [String: Any])
        let rules = try XCTUnwrap(policy["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains { ($0["process_path"] as? [String]) == ["/usr/bin/ssh"]
            && $0["ancestor_process_path_regex"] != nil && ($0["outbound"] as? String) == "proxy-us" })
        XCTAssertTrue(rules.contains { rule in
            guard let branches = rule["rules"] as? [[String: Any]] else { return false }
            return branches.contains { $0["ancestor_process_path_regex"] != nil }
        })
        let prompts = try XCTUnwrap(policy["prompts"] as? [[String: Any]])
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(prompts[0]["exclude_process_paths"] as? [String], ["/usr/bin/ssh"])
        XCTAssertEqual(prompts[0]["saved_child_paths"] as? [String], ["/usr/bin/ssh"])
        XCTAssertEqual(policy["prompt_local_children"] as? Bool, true)
        let promptPatterns = try XCTUnwrap(prompts[0]["process_path_regex"] as? [String])
        let knownPatterns = try XCTUnwrap(policy["known_process_path_regex"] as? [String])
        let bundledChild = app.bundlePath + "/Contents/Resources/runtime/node/bin/node"
        XCTAssertTrue(promptPatterns.contains { app.executablePath.range(of: $0, options: .regularExpression) != nil })
        XCTAssertFalse(promptPatterns.contains { bundledChild.range(of: $0, options: .regularExpression) != nil })
        XCTAssertTrue(knownPatterns.contains { bundledChild.range(of: $0, options: .regularExpression) != nil })
        XCTAssertEqual(policy["ask_unknown_processes"] as? Bool, false)
        XCTAssertEqual(policy["prompt_local_connections"] as? Bool, false)
        XCTAssertEqual(policy["control_unattributed_connections"] as? Bool, false)
        XCTAssertEqual(policy["prompt_every_connection"] as? Bool, false)
        XCTAssertEqual(policy["initial_prompt_required"] as? Bool, true)
        XCTAssertEqual(policy["local_outbound"] as? String, SingBoxConfigurationGenerator.localDirectTag)
        XCTAssertFalse((policy["known_process_path_regex"] as? [String] ?? []).isEmpty)

        if let binary = ProcessInfo.processInfo.environment["IPFEAT_PATCHED_SING_BOX"] {
            let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-live-\(UUID()).json")
            let policyURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-policy-\(UUID()).json")
            defer {
                try? FileManager.default.removeItem(at: baseURL)
                try? FileManager.default.removeItem(at: policyURL)
            }
            try changed.base.write(to: baseURL)
            try changed.policy.write(to: policyURL)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["check", "-c", baseURL.path, "--ipfeat-policy", policyURL.path]
            let output = Pipe()
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0,
                           String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
    }

    func testPatchCompatibilityOptionsOnlyChangeLivePolicy() throws {
        let before = RoutingConfiguration(mainConfigurationJSON: mainConfiguration)
        var after = before
        after.promptLocalIPv4Connections = true
        after.controlUnattributedConnections = true
        after.promptEveryConnection = true
        after.interceptionPromptConfigured = true
        after.dynamicLocalRouting = false

        let original = try SingBoxConfigurationGenerator.liveConfiguration(for: before)
        let changed = try SingBoxConfigurationGenerator.liveConfiguration(for: after)
        XCTAssertEqual(original.base, changed.base, "Compatibility toggles must not restart the TUN")

        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: changed.policy) as? [String: Any])
        XCTAssertEqual(policy["prompt_local_connections"] as? Bool, true)
        XCTAssertEqual(policy["control_unattributed_connections"] as? Bool, true)
        XCTAssertEqual(policy["prompt_every_connection"] as? Bool, true)
        XCTAssertEqual(policy["initial_prompt_required"] as? Bool, false)
        XCTAssertEqual(policy["local_outbound"] as? String, SingBoxConfigurationGenerator.localDirectTag)

        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: changed.base) as? [String: Any])
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        XCTAssertNotNil(outbounds.first { ($0["tag"] as? String) == SingBoxConfigurationGenerator.localDirectTag })

        let restored = try JSONDecoder().decode(RoutingConfiguration.self, from: JSONEncoder().encode(after))
        XCTAssertTrue(restored.promptLocalIPv4Connections)
        XCTAssertTrue(restored.controlUnattributedConnections)
        XCTAssertTrue(restored.promptEveryConnection)
        XCTAssertTrue(restored.interceptionPromptConfigured)
        XCTAssertFalse(restored.dynamicLocalRouting)
    }

    func testExplicitGlobalCommandSkipsChildPrompt() throws {
        let profile = RoutingProfile(name: "Proxy", outboundTag: "proxy-us")
        var app = application(name: "iTerm", profileID: profile.id)
        app.askChildCommands = true
        let command = RoutedCommand(name: "ssh", executablePath: "/usr/bin/ssh", profileID: profile.id)
        let config = RoutingConfiguration(profiles: [profile], applications: [app], commands: [command],
                                          mainConfigurationJSON: mainConfiguration)
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: config)
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: live.policy) as? [String: Any])
        let prompts = try XCTUnwrap(policy["prompts"] as? [[String: Any]])
        XCTAssertTrue((prompts[0]["exclude_process_paths"] as? [String])?.contains("/usr/bin/ssh") == true)
    }

    func testCommandRoutesLocalIPv4BeforeSelectedProxyAndPersists() throws {
        let profile = RoutingProfile(name: "Proxy", outboundTag: "proxy-us")
        let command = RoutedCommand(name: "ssh", executablePath: "/usr/bin/ssh", profileID: profile.id)
        let en0 = try XCTUnwrap(LocalIPv4Network(interface: "en0", address: 0xc0a8_0bf5, mask: 0xffff_ff00))
        let en6 = try XCTUnwrap(LocalIPv4Network(interface: "en6", address: 0xc0a8_4dc8, mask: 0xffff_ff00))
        let config = RoutingConfiguration(profiles: [profile], commands: [command],
                                          mainConfigurationJSON: mainConfiguration,
                                          defaultRoute: .outbound("direct"))
        let decoded = try JSONDecoder().decode(RoutingConfiguration.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.commands, [command])
        let data = try SingBoxConfigurationGenerator.data(for: decoded, localNetworks: [en0, en6])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rules = try XCTUnwrap((root["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        let matching = rules.enumerated().filter {
            ($0.element["process_path"] as? [String])?.contains("/usr/bin/ssh") == true
        }
        let lan = try XCTUnwrap(matching.first { ($0.element["ip_cidr"] as? [String]) == [en0.cidr] })
        let fallback = try XCTUnwrap(matching.first { ($0.element["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true })
        let publicRoute = try XCTUnwrap(matching.first { $0.element["ip_cidr"] == nil })
        XCTAssertEqual(lan.element["outbound"] as? String, en0.outboundTag)
        XCTAssertEqual(fallback.element["outbound"] as? String, SingBoxConfigurationGenerator.localDirectTag)
        XCTAssertEqual(publicRoute.element["outbound"] as? String, "proxy-us")
        XCTAssertLessThan(lan.offset, fallback.offset)
        XCTAssertLessThan(fallback.offset, publicRoute.offset)
        if let binary = NewServerConfiguration.availableBinary() {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-command-\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["check", "-c", url.path]
            let output = Pipe()
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0,
                           String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
    }

    func testUnassignedCommandInheritsDefaultForAllDestinations() throws {
        let command = RoutedCommand(name: "ssh", executablePath: "/usr/bin/ssh")
        let config = RoutingConfiguration(commands: [command], mainConfigurationJSON: mainConfiguration,
                                          defaultRoute: .outbound("proxy-us"))
        let rules = try XCTUnwrap((root(for: config)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        let commandRules = rules.filter { ($0["process_path"] as? [String])?.contains("/usr/bin/ssh") == true }
        XCTAssertTrue(commandRules.isEmpty)
        XCTAssertTrue(rules.contains {
            ($0["inbound"] as? [String]) == [SingBoxConfigurationGenerator.managedInboundTag]
                && ($0["outbound"] as? String) == "proxy-us"
        })

        var disabled = config
        disabled.commands[0].enabled = false
        let disabledRules = try XCTUnwrap((root(for: disabled)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertFalse(disabledRules.contains { $0["process_path"] != nil })
    }

    func testPersonalProfileOverridesGroupProfile() throws {
        let groupProfile = RoutingProfile(name: "Group", outboundTag: "proxy-de")
        let appProfile = RoutingProfile(name: "App", outboundTag: "proxy-us")
        let group = RoutingGroup(id: UUID(), name: "Work", profileID: groupProfile.id)
        let app = application(name: "Browser", groupID: group.id, profileID: appProfile.id)
        let configuration = RoutingConfiguration(
            profiles: [groupProfile, appProfile], groups: [group], applications: [app],
            mainConfigurationJSON: mainConfiguration
        )

        let generated = try root(for: configuration)
        let route = try XCTUnwrap(generated["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first { $0["process_path_regex"] != nil && $0["ip_cidr"] == nil }?["outbound"] as? String, "proxy-us")
        XCTAssertEqual(rules.last?["outbound"] as? String, "direct")

        var inherited = configuration
        inherited.applications[0].profileID = nil
        let inheritedRules = try XCTUnwrap((root(for: inherited)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertEqual(inheritedRules.first { $0["process_path_regex"] != nil && $0["ip_cidr"] == nil }?["outbound"] as? String, "proxy-de")
    }

    func testPerApplicationLocalAccessPrecedesGroupProxyAndBlockRoutes() throws {
        let groupProfile = RoutingProfile(name: "Proxy", outboundTag: "proxy-de")
        let personalProfile = RoutingProfile(name: "Personal", outboundTag: "proxy-us")
        let group = RoutingGroup(name: "Work", profileID: groupProfile.id)
        var groupedApp = application(name: "Grouped", groupID: group.id, profileID: personalProfile.id)
        groupedApp.allowLocalNetwork = true
        var blockedApp = application(name: "Blocked", profileID: RoutingProfile.block.id)
        blockedApp.allowLocalNetwork = true
        var defaultApp = application(name: "Default", profileID: nil)
        defaultApp.allowLocalNetwork = true
        let network = try XCTUnwrap(LocalIPv4Network(interface: "en0", address: 0xc0a8_0b64, mask: 0xffff_ff00))
        let configuration = RoutingConfiguration(
            profiles: [groupProfile, personalProfile, .block], groups: [group],
            applications: [groupedApp, blockedApp, defaultApp],
            mainConfigurationJSON: mainConfiguration, defaultRoute: .block
        )
        let data = try SingBoxConfigurationGenerator.data(for: configuration, localNetworks: [network])
        let generated = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let rules = try XCTUnwrap((generated?["route"] as? [String: Any])?["rules"] as? [[String: Any]])

        let matching = rules.enumerated().filter { matches(groupedApp.executablePath, rule: $0.element) }
        let privateFallback = try XCTUnwrap(matching.first { ($0.element["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true })
        XCTAssertEqual(privateFallback.element["outbound"] as? String, SingBoxConfigurationGenerator.localDirectTag)
        XCTAssertFalse(matching.contains { ($0.element["outbound"] as? String) == network.outboundTag })
        let groupProxy = try XCTUnwrap(rules.firstIndex { matches(groupedApp.executablePath, rule: $0)
            && ($0["outbound"] as? String) == "proxy-us" })
        let localGroup = try XCTUnwrap(rules.firstIndex { matches(groupedApp.executablePath, rule: $0)
            && ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        XCTAssertLessThan(localGroup, groupProxy)
        XCTAssertFalse(rules.contains { matches(groupedApp.executablePath, rule: $0)
            && ($0["outbound"] as? String) == "proxy-de" })
        let blockReject = try XCTUnwrap(rules.firstIndex { matches(blockedApp.executablePath, rule: $0)
            && ($0["action"] as? String) == "reject" })
        XCTAssertFalse(rules.contains { matches(blockedApp.executablePath, rule: $0)
            && ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        XCTAssertFalse(rules.contains { matches(defaultApp.executablePath, rule: $0) })
        XCTAssertLessThan(blockReject, rules.count)

        if let binary = NewServerConfiguration.availableBinary() {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-local-access-\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["check", "-c", url.path]
            let errorOutput = Pipe()
            process.standardError = errorOutput
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0,
                           String(decoding: errorOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
    }

    func testLegacyApplicationFlagsDefaultOff() throws {
        let app = application(name: "Old", profileID: nil)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(app)) as? [String: Any])
        object.removeValue(forKey: "allowLocalNetwork")
        object.removeValue(forKey: "askChildCommands")
        let decoded = try JSONDecoder().decode(RoutedApplication.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(decoded.allowLocalNetwork)
        XCTAssertFalse(decoded.askChildCommands)
        var updated = decoded
        updated.allowLocalNetwork = true
        XCTAssertTrue(try JSONDecoder().decode(RoutedApplication.self, from: JSONEncoder().encode(updated)).allowLocalNetwork)
    }

    func testPromptCompatibilitySettingsDecodeAndGeneratePolicy() throws {
        let configuration = RoutingConfiguration()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
        object["askUnknownProcesses"] = false
        object["promptEveryConnection"] = true
        object["interceptionPromptConfigured"] = true
        let decoded = try JSONDecoder().decode(RoutingConfiguration.self, from: JSONSerialization.data(withJSONObject: object))
        let policy = try SingBoxConfigurationGenerator.liveConfiguration(for: decoded).policy
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: policy) as? [String: Any])
        XCTAssertEqual(document["ask_unknown_processes"] as? Bool, false)
        XCTAssertEqual(document["prompt_every_connection"] as? Bool, true)
        XCTAssertEqual(document["initial_prompt_required"] as? Bool, false)
    }

    func testSavedProcessGroupKeepsRoutesAndPromptsForChildren() throws {
        let parent = SavedProcessRoute(executablePath: "/Applications/Cursor.app/Contents/MacOS/Cursor",
                                       route: .outbound("proxy-us"))
        var configuration = RoutingConfiguration(mainConfigurationJSON: mainConfiguration)
        configuration.savedProcessRoutes = [parent]
        configuration.ensureSavedProcessGroup()
        XCTAssertEqual(configuration.savedProcessRoutes[0].groupID, RoutingConfiguration.savedProcessGroupID)
        XCTAssertTrue(configuration.groups[0].usesIndividualRoutes)
        configuration.childCommandChoices = [ChildCommandChoice(applicationID: parent.id,
                                                                 executablePath: "/usr/bin/ssh",
                                                                 route: .outbound("proxy-de"))]
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
        let policyData = live.policy
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: policyData) as? [String: Any])
        let prompts = try XCTUnwrap(policy["prompts"] as? [[String: Any]])
        let parentPrompt = try XCTUnwrap(prompts.first { ($0["application_id"] as? String) == parent.id.uuidString })
        let patterns = try XCTUnwrap(parentPrompt["process_path_regex"] as? [String])
        XCTAssertTrue(try patterns.contains { pattern in
            try NSRegularExpression(pattern: pattern).firstMatch(in: parent.executablePath,
                range: NSRange(parent.executablePath.startIndex..., in: parent.executablePath)) != nil
        })
        let rules = try XCTUnwrap(policy["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains { ($0["process_path"] as? [String])?.contains(parent.executablePath) == true &&
            ($0["outbound"] as? String) == "proxy-us" && $0["ip_cidr"] == nil })
        XCTAssertTrue(rules.contains { ($0["process_path"] as? [String]) == ["/usr/bin/ssh"] &&
            $0["ancestor_process_path_regex"] != nil && ($0["outbound"] as? String) == "proxy-de" })
        if let binary = ProcessInfo.processInfo.environment["IPFEAT_PATCHED_SING_BOX"] {
            let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-saved-parent-\(UUID()).json")
            let policyURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-saved-parent-policy-\(UUID()).json")
            defer {
                try? FileManager.default.removeItem(at: baseURL)
                try? FileManager.default.removeItem(at: policyURL)
            }
            try live.base.write(to: baseURL)
            try live.policy.write(to: policyURL)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["check", "-c", baseURL.path, "--ipfeat-policy", policyURL.path]
            let output = Pipe()
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0,
                           String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
    }

    func testLegacySavedRouteKeepsChildPromptOffWhileNewRouteDefaultsOn() throws {
        let fresh = SavedProcessRoute(executablePath: "/usr/bin/git", route: .outbound("proxy-us"))
        XCTAssertTrue(fresh.askChildCommands)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(fresh)) as? [String: Any])
        object.removeValue(forKey: "askChildCommands")
        let legacy = try JSONDecoder().decode(SavedProcessRoute.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(legacy.askChildCommands)
    }

    func testSavedProcessPromptMigrationEnablesExistingRoutesOnlyOnce() {
        var configuration = RoutingConfiguration()
        configuration.savedProcessRoutes = [SavedProcessRoute(executablePath: "/usr/bin/git",
                                                               route: .outbound("direct"),
                                                               askChildCommands: false)]
        configuration.ensureSavedProcessGroup()
        XCTAssertTrue(configuration.savedProcessRoutes[0].askChildCommands)
        XCTAssertTrue(configuration.savedProcessChildPromptsMigrated)
        configuration.savedProcessRoutes[0].askChildCommands = false
        configuration.ensureSavedProcessGroup()
        XCTAssertFalse(configuration.savedProcessRoutes[0].askChildCommands)
    }

    func testSavedProcessLocalPermissionControlsPrivateRouteAndSurvivesCoding() throws {
        var configuration = RoutingConfiguration(mainConfigurationJSON: mainConfiguration)
        let process = SavedProcessRoute(executablePath: "/usr/bin/vncviewer",
                                        route: .outbound("proxy-us"), allowLocalNetwork: false)
        configuration.savedProcessRoutes = [process]
        let restored = try JSONDecoder().decode(RoutingConfiguration.self,
                                                from: JSONEncoder().encode(configuration))
        XCTAssertFalse(restored.savedProcessRoutes[0].allowLocalNetwork)
        let denied = try SingBoxConfigurationGenerator.liveConfiguration(for: restored).policy
        let deniedRules = try XCTUnwrap((JSONSerialization.jsonObject(with: denied) as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertTrue(deniedRules.contains { ($0["process_path"] as? [String])?.contains(process.executablePath) == true &&
            ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        XCTAssertFalse(deniedRules.contains { ($0["process_path"] as? [String])?.contains(process.executablePath) == true &&
            ($0["action"] as? String) == "reject" })
        XCTAssertTrue(deniedRules.contains { ($0["process_path"] as? [String])?.contains(process.executablePath) == true &&
            ($0["outbound"] as? String) == "proxy-us" && $0["ip_cidr"] == nil })

        configuration.savedProcessRoutes[0].allowLocalNetwork = true
        let allowed = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration).policy
        let allowedRules = try XCTUnwrap((JSONSerialization.jsonObject(with: allowed) as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertTrue(allowedRules.contains { ($0["process_path"] as? [String])?.contains(process.executablePath) == true &&
            ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag &&
            ($0["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true })
    }

    func testManagedRulesComeBeforeMainConfigurationRules() throws {
        let profile = RoutingProfile(name: "VPN", outboundTag: "proxy-de")
        let configuration = RoutingConfiguration(
            profiles: [profile], applications: [application(name: "One", profileID: profile.id)],
            mainConfigurationJSON: mainConfiguration
        )

        let root = try root(for: configuration)
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let appPath = configuration.applications[0].executablePath
        let localIndex = try XCTUnwrap(rules.firstIndex { matches(appPath, rule: $0)
            && ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        let proxyIndex = try XCTUnwrap(rules.firstIndex { matches(appPath, rule: $0)
            && ($0["outbound"] as? String) == "proxy-de" })
        let defaultIndex = try XCTUnwrap(rules.firstIndex { ($0["inbound"] as? [String]) == [SingBoxConfigurationGenerator.managedInboundTag]
            && $0["ip_cidr"] == nil && ($0["outbound"] as? String) == "direct" })
        XCTAssertLessThan(localIndex, proxyIndex)
        XCTAssertLessThan(proxyIndex, defaultIndex)
        XCTAssertEqual(rules.last?["outbound"] as? String, "direct")
    }

    func testSelectedDefaultRouteCoversUnassignedAppsBeforeImportedRules() throws {
        let unassigned = application(name: "Ordinary", profileID: nil)
        let configuration = RoutingConfiguration(
            applications: [unassigned], mainConfigurationJSON: mainConfiguration,
            defaultRoute: .outbound("proxy-us")
        )
        let root = try root(for: configuration)
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(route["final"] as? String, "proxy-us")
        XCTAssertTrue(rules.contains {
            ($0["inbound"] as? [String]) == [SingBoxConfigurationGenerator.managedInboundTag]
                && ($0["outbound"] as? String) == "proxy-us"
        })
        XCTAssertEqual(rules.last?["outbound"] as? String, "direct")
        XCTAssertFalse(rules.contains { matches(unassigned.executablePath, rule: $0) })
    }

    func testDefaultRouteChoiceSurvivesPersistence() throws {
        for choice in [DefaultRoute.outbound("proxy-us"), .localOnly, .block] {
            let saved = RoutingConfiguration(defaultRoute: choice)
            let decoded = try JSONDecoder().decode(RoutingConfiguration.self, from: JSONEncoder().encode(saved))
            XCTAssertEqual(decoded.defaultRoute, choice)
        }
    }

    func testGroupColorPersistsAndOldGroupsUseBlue() throws {
        let group = RoutingGroup(name: "Work", profileID: nil, color: .orange)
        let decoded = try JSONDecoder().decode(RoutingGroup.self, from: JSONEncoder().encode(group))
        XCTAssertEqual(decoded.color, .orange)

        let oldJSON = """
        {"id":"\(group.id.uuidString)","name":"Work","profileID":null}
        """
        let oldGroup = try JSONDecoder().decode(RoutingGroup.self, from: Data(oldJSON.utf8))
        XCTAssertEqual(oldGroup.color, .blue)
    }

    func testGroupWithoutProfileKeepsPersonalProfile() throws {
        let personal = RoutingProfile(name: "Personal", outboundTag: "proxy-us")
        let group = RoutingGroup(name: "Work", profileID: nil)
        let app = application(name: "Browser", groupID: group.id, profileID: personal.id)
        let configuration = RoutingConfiguration(
            profiles: [personal], groups: [group], applications: [app],
            mainConfigurationJSON: mainConfiguration, defaultRoute: .outbound("proxy-de")
        )
        XCTAssertEqual(SingBoxConfigurationGenerator.effectiveProfileID(for: app, configuration: configuration), personal.id)
        let rules = try XCTUnwrap((root(for: configuration)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains { matches(app.executablePath, rule: $0) && ($0["outbound"] as? String) == "proxy-us" })
    }

    func testLocalAndBlockedDefaultsRejectUnassignedTunTraffic() throws {
        for choice in [DefaultRoute.localOnly, .block] {
            let configuration = RoutingConfiguration(
                mainConfigurationJSON: mainConfiguration, defaultRoute: choice
            )
            let route = try XCTUnwrap(root(for: configuration)["route"] as? [String: Any])
            let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
            let defaultRules = rules.filter {
                ($0["inbound"] as? [String]) == [SingBoxConfigurationGenerator.managedInboundTag]
                    && $0["port"] == nil && $0["ip_version"] == nil
            }
            XCTAssertEqual(defaultRules.last?["action"] as? String, "reject")
            if choice == .localOnly {
                XCTAssertEqual(defaultRules.first?["ip_cidr"] as? [String], ["127.0.0.0/8"])
            } else {
                XCTAssertEqual(defaultRules.count, 1)
            }
        }
    }

    func testWebKitProxyRulePrecedesLocalOnlyDefaultAndPersists() throws {
        let main = mainConfiguration.replacingOccurrences(of: "proxy-us", with: "proxy")
        let configuration = RoutingConfiguration(mainConfigurationJSON: main,
                                                  defaultRoute: .localOnly,
                                                  webKitProxyEnabled: true)
        let decoded = try JSONDecoder().decode(RoutingConfiguration.self, from: JSONEncoder().encode(configuration))
        XCTAssertTrue(decoded.webKitProxyEnabled)
        let rules = try XCTUnwrap((root(for: decoded)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        let webKitIndex = try XCTUnwrap(rules.firstIndex { ($0["process_name"] as? [String]) == ["com.apple.WebKit.Networking"]
            && $0["ip_cidr"] == nil })
        let defaultIndex = try XCTUnwrap(rules.firstIndex {
            ($0["inbound"] as? [String]) == [SingBoxConfigurationGenerator.managedInboundTag]
                && ($0["action"] as? String) == "reject"
        })
        XCTAssertLessThan(webKitIndex, defaultIndex)
        XCTAssertEqual(rules[webKitIndex]["outbound"] as? String, "proxy")
        XCTAssertEqual(rules[webKitIndex]["inbound"] as? [String], [SingBoxConfigurationGenerator.managedInboundTag])

        let withoutWebKit = RoutingConfiguration(mainConfigurationJSON: main, defaultRoute: .localOnly)
        let otherRules = try XCTUnwrap((root(for: withoutWebKit)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertFalse(otherRules.contains { $0["process_name"] != nil })
        XCTAssertThrowsError(try root(for: RoutingConfiguration(mainConfigurationJSON: mainConfiguration,
                                                                webKitProxyEnabled: true)))
    }

    func testWebKitUsesSelectedProfileIncludingRestrictedRoutes() throws {
        let profile = RoutingProfile(name: "Other server", outboundTag: "proxy-de")
        let configuration = RoutingConfiguration(profiles: [profile], mainConfigurationJSON: mainConfiguration,
                                                 defaultRoute: .localOnly, webKitProfileID: profile.id)
        let restored = try JSONDecoder().decode(RoutingConfiguration.self, from: JSONEncoder().encode(configuration))
        XCTAssertEqual(restored.webKitProfileID, profile.id)
        let rules = try XCTUnwrap((root(for: restored)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        let selected = try XCTUnwrap(rules.first { ($0["process_name"] as? [String]) == ["com.apple.WebKit.Networking"]
            && $0["ip_cidr"] == nil })
        XCTAssertEqual(selected["outbound"] as? String, "proxy-de")

        let blocked = RoutingConfiguration(profiles: [.block], mainConfigurationJSON: mainConfiguration,
                                           webKitProfileID: RoutingProfile.block.id)
        let blockRules = try XCTUnwrap((root(for: blocked)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertEqual(blockRules.first { ($0["process_name"] as? [String]) == ["com.apple.WebKit.Networking"] }?["action"] as? String,
                       "reject")

        let local = RoutingConfiguration(profiles: [.localOnly], mainConfigurationJSON: mainConfiguration,
                                         webKitProfileID: RoutingProfile.localOnly.id)
        let localRules = try XCTUnwrap((root(for: local)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        let webKitRules = localRules.filter { ($0["process_name"] as? [String]) == ["com.apple.WebKit.Networking"] }
        XCTAssertEqual(webKitRules.count, 2)
        XCTAssertEqual(webKitRules[0]["ip_cidr"] as? [String], ["127.0.0.0/8"])
        XCTAssertEqual(webKitRules[1]["action"] as? String, "reject")

        let lan = RoutingConfiguration(profiles: [.localNetwork], mainConfigurationJSON: mainConfiguration,
                                       webKitProfileID: RoutingProfile.localNetwork.id)
        let lanRules = try XCTUnwrap((root(for: lan)["route"] as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertTrue(lanRules.contains { ($0["process_name"] as? [String]) == ["com.apple.WebKit.Networking"]
            && ($0["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true })
        XCTAssertTrue(lanRules.contains { ($0["process_name"] as? [String]) == ["com.apple.WebKit.Networking"]
            && ($0["action"] as? String) == "reject" })
    }

    func testWebKitProfileChangeUpdatesLivePolicyWithoutRestartingTun() throws {
        let first = RoutingProfile(name: "First", outboundTag: "proxy-us")
        let second = RoutingProfile(name: "Second", outboundTag: "proxy-de")
        var configuration = RoutingConfiguration(profiles: [first, second],
                                                 mainConfigurationJSON: mainConfiguration,
                                                 webKitProfileID: first.id)
        let before = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
        configuration.webKitProfileID = second.id
        let after = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
        XCTAssertEqual(before.base, after.base)
        XCTAssertNotEqual(before.policy, after.policy)
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: after.policy) as? [String: Any])
        let rules = try XCTUnwrap(policy["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first { ($0["process_name"] as? [String]) == ["com.apple.WebKit.Networking"]
            && $0["ip_cidr"] == nil }?["outbound"] as? String,
                       "proxy-de")
    }

    func testApplicationRouteIncludesBundledHelpersWithoutMatchingOtherApps() throws {
        let profile = RoutingProfile(name: "VPN", outboundTag: "proxy-de")
        let app = application(name: "Blisk (Dev)", profileID: profile.id)
        let configuration = RoutingConfiguration(
            profiles: [profile], applications: [app], mainConfigurationJSON: mainConfiguration
        )
        let root = try root(for: configuration)
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let managed = try XCTUnwrap(rules.first { ($0["outbound"] as? String) == "proxy-de" && $0["process_path_regex"] != nil })
        XCTAssertTrue(matches(app.executablePath, rule: managed))
        XCTAssertTrue(matches(
            "/Applications/Blisk (Dev).app/Contents/Frameworks/Blisk.framework/Helpers/Blisk Helper.app/Contents/MacOS/Blisk Helper",
            rule: managed
        ))
        XCTAssertFalse(matches("/Applications/Blisk (Dev).app.backup/Contents/MacOS/Blisk", rule: managed))
        XCTAssertFalse(matches("/Applications/Other.app/Contents/MacOS/Other", rule: managed))
    }

    func testUnknownOutboundFailsClosedAtGeneration() {
        let profile = RoutingProfile(name: "Broken", outboundTag: "missing")
        let configuration = RoutingConfiguration(
            profiles: [profile], applications: [application(name: "App", profileID: profile.id)],
            mainConfigurationJSON: mainConfiguration
        )
        XCTAssertThrowsError(try SingBoxConfigurationGenerator.data(for: configuration))
    }

    func testGeneratorPreservesMainConfigurationAndAddsStableTun() throws {
        let root = try root(for: RoutingConfiguration(mainConfigurationJSON: mainConfiguration))
        let inbounds = try XCTUnwrap(root["inbounds"] as? [[String: Any]])
        XCTAssertNil(inbounds.first?["interface_name"])
        XCTAssertEqual(inbounds.first?["route_exclude_address"] as? [String], ["255.255.255.255/32"])
        let dns = try XCTUnwrap(root["dns"] as? [String: Any])
        XCTAssertEqual(dns["strategy"] as? String, "ipv4_only")
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules[0]["action"] as? String, "reject")
        XCTAssertEqual(rules[0]["ip_version"] as? Int, 6)
        let dnsRule = try XCTUnwrap(rules.first { ($0["action"] as? String) == "hijack-dns" })
        XCTAssertEqual(dnsRule["type"] as? String, "logical")
        let dnsConditions = try XCTUnwrap(dnsRule["rules"] as? [[String: Any]])
        XCTAssertTrue(dnsConditions.contains { ($0["port"] as? [Int]) == [53] })
        XCTAssertTrue(dnsConditions.contains { ($0["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true
            && ($0["invert"] as? Bool) == true })
        let experimental = try XCTUnwrap(root["experimental"] as? [String: Any])
        XCTAssertEqual(experimental["cache_file"] as? [String: Bool], ["enabled": true])
    }

    func testImportedTunIsReplacedButOtherInboundsRemain() throws {
        let json = mainConfiguration.replacingOccurrences(
            of: "\"outbounds\": [",
            with: "\"inbounds\": [{\"type\":\"tun\",\"tag\":\"old-tun\"},{\"type\":\"mixed\",\"tag\":\"mixed-in\",\"listen\":\"127.0.0.1\",\"listen_port\":2080}], \"outbounds\": ["
        )
        let root = try root(for: RoutingConfiguration(mainConfigurationJSON: json))
        let inbounds = try XCTUnwrap(root["inbounds"] as? [[String: Any]])
        XCTAssertEqual(inbounds.filter { ($0["type"] as? String) == "tun" }.count, 1)
        XCTAssertNil(inbounds.first?["interface_name"])
        XCTAssertTrue(inbounds.contains { ($0["tag"] as? String) == "mixed-in" })
        XCTAssertFalse(inbounds.contains { ($0["tag"] as? String) == "old-tun" })
    }

    func testGeneratedConfigurationPassesInstalledSingBox() throws {
        let binary = "/opt/homebrew/bin/sing-box"
        guard FileManager.default.isExecutableFile(atPath: binary) else { throw XCTSkip("sing-box is not installed") }
        let profile = RoutingProfile(name: "Proxy", outboundTag: "proxy-de")
        for defaultRoute in [DefaultRoute.outbound("proxy-us"), .localOnly, .block] {
            let data = try SingBoxConfigurationGenerator.data(for: RoutingConfiguration(
                profiles: [profile], applications: [application(name: "Browser", profileID: profile.id)],
                mainConfigurationJSON: mainConfiguration, defaultRoute: defaultRoute
            ))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-test-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["check", "-c", url.path]
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            process.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(process.terminationStatus, 0, "\(defaultRoute): \(output)")
        }
        let webKitData = try SingBoxConfigurationGenerator.data(for: RoutingConfiguration(
            mainConfigurationJSON: mainConfiguration.replacingOccurrences(of: "proxy-us", with: "proxy"),
            defaultRoute: .localOnly, webKitProxyEnabled: true
        ))
        let webKitURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-webkit-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: webKitURL) }
        try webKitData.write(to: webKitURL)
        let webKitCheck = Process()
        webKitCheck.executableURL = URL(fileURLWithPath: binary)
        webKitCheck.arguments = ["check", "-c", webKitURL.path]
        let webKitOutput = Pipe()
        webKitCheck.standardError = webKitOutput
        try webKitCheck.run()
        webKitCheck.waitUntilExit()
        XCTAssertEqual(webKitCheck.terminationStatus, 0,
                       String(decoding: webKitOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testGeneratedConfigurationHasNoPublicIPProbeInbounds() throws {
        let profile = RoutingProfile(name: "Shared", outboundTag: "proxy-de")
        let configuration = RoutingConfiguration(
            profiles: [profile],
            applications: [
                application(name: "One", profileID: profile.id),
                application(name: "Two", profileID: profile.id)
            ],
            mainConfigurationJSON: mainConfiguration
        )
        let generated = try root(for: configuration)
        let inbounds = try XCTUnwrap(generated["inbounds"] as? [[String: Any]])
        let probes = inbounds.filter { ($0["tag"] as? String)?.hasPrefix("ipfeat-probe-") == true }
        XCTAssertTrue(probes.isEmpty)
    }

    func testDisabledApplicationDoesNotCreateRoute() throws {
        let profile = RoutingProfile(name: "Group", outboundTag: "proxy-de")
        let group = RoutingGroup(id: UUID(), name: "Work", profileID: profile.id)
        var app = application(name: "Browser", groupID: group.id, profileID: nil)
        app.enabled = false
        let configuration = RoutingConfiguration(
            profiles: [profile], groups: [group], applications: [app],
            mainConfigurationJSON: mainConfiguration
        )

        let generated = try root(for: configuration)
        let route = try XCTUnwrap(generated["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertFalse(rules.contains { matches(app.executablePath, rule: $0) })
    }

    func testRedirectOverridesTCPAndRejectsQUIC() throws {
        let app = application(name: "Blisk", profileID: RoutingProfile.localNetwork.id)
        let redirect = ApplicationRedirect(
            id: UUID(), applicationID: app.id, sourceDomain: "example.com", sourcePort: 443,
            targetAddress: "192.168.101.200", targetPort: 32445, enabled: true
        )
        let configuration = RoutingConfiguration(
            profiles: [.block, .localOnly, .localNetwork], applications: [app],
            mainConfigurationJSON: mainConfiguration, redirects: [redirect]
        )
        let generated = try root(for: configuration)
        let route = try XCTUnwrap(generated["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let tcp = try XCTUnwrap(rules.first { ($0["override_address"] as? String) == "192.168.101.200" })
        XCTAssertEqual(tcp["override_port"] as? Int, 32445)
        XCTAssertEqual(tcp["outbound"] as? String, "ipfeat-local-direct")
        XCTAssertTrue(matches(
            "/Applications/Blisk.app/Contents/Frameworks/Blisk.framework/Helpers/Blisk Helper.app/Contents/MacOS/Blisk Helper",
            rule: tcp
        ))
        XCTAssertTrue(rules.contains { ($0["network"] as? String) == "udp" && ($0["action"] as? String) == "reject" })
    }

    func testBuiltInBlockProfileRejectsAllApplicationTraffic() throws {
        let app = application(name: "Offline", profileID: RoutingProfile.block.id)
        let generated = try root(for: RoutingConfiguration(
            profiles: [.block, .localOnly, .localNetwork], applications: [app],
            mainConfigurationJSON: mainConfiguration
        ))
        let route = try XCTUnwrap(generated["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains {
            matches("/Applications/Offline.app/Contents/Helpers/Network Helper", rule: $0) &&
            ($0["action"] as? String) == "reject"
        })
    }

    func testLocalPermissionsAreIndependentOfInternetRoutes() throws {
        var configuration = RoutingConfiguration(mainConfigurationJSON: mainConfiguration, defaultRoute: .outbound("proxy-us"))
        let parent = application(name: "Terminal", profileID: nil)
        configuration.applications = [parent]
        configuration.childCommandChoices = [
            ChildCommandChoice(applicationID: parent.id, executablePath: "/usr/bin/ssh", route: .outbound("proxy-us"))
        ]
        configuration.localNetworkPermissions = [
            LocalNetworkPermission(executablePath: parent.executablePath),
            LocalNetworkPermission(parentID: parent.id, executablePath: "/usr/bin/ssh")
        ]
        let restored = try JSONDecoder().decode(RoutingConfiguration.self, from: JSONEncoder().encode(configuration))
        XCTAssertEqual(restored.localNetworkPermissions, configuration.localNetworkPermissions)
        XCTAssertEqual(restored.childCommandChoices, configuration.childCommandChoices)
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: restored)
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: live.policy) as? [String: Any])
        let permissions = try XCTUnwrap(policy["local_permissions"] as? [[String: String]])
        XCTAssertTrue(permissions.contains(["parent_id": "", "process_path": parent.executablePath]))
        XCTAssertTrue(permissions.contains(["parent_id": parent.id.uuidString, "process_path": "/usr/bin/ssh"]))
        let rules = try XCTUnwrap(policy["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains {
            ($0["process_path"] as? [String])?.contains("/usr/bin/ssh") == true
                && ($0["outbound"] as? String) == "proxy-us"
        })
    }

    func testLivePolicyUsesAttachedInterfacesWithoutInstallingLANRoutes() throws {
        let en0 = try XCTUnwrap(LocalIPv4Network(interface: "en0", address: 0xc0a8_0bf5, mask: 0xffff_ff00))
        let en6 = try XCTUnwrap(LocalIPv4Network(interface: "en6", address: 0xc0a8_4dc8, mask: 0xffff_ff00))
        let en7 = try XCTUnwrap(LocalIPv4Network(interface: "en7", address: 0x6440_0000, mask: 0xffff_fffe))
        let configuration = RoutingConfiguration(mainConfigurationJSON: mainConfiguration, defaultRoute: .block)
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration, localNetworks: [en7, en6, en0])
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: live.policy) as? [String: Any])
        XCTAssertNil(policy["lan_capture_routes"])
        XCTAssertEqual(policy["prompt_local_children"] as? Bool, true)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: live.base) as? [String: Any])
        let inbounds = try XCTUnwrap(root["inbounds"] as? [[String: Any]])
        let tun = try XCTUnwrap(inbounds.first { $0["tag"] as? String == SingBoxConfigurationGenerator.managedInboundTag })
        XCTAssertNil(tun["route_address"])
        XCTAssertEqual(tun["route_exclude_address"] as? [String], ["255.255.255.255/32"])
        let interfaces = try XCTUnwrap(policy["local_networks"] as? [[String: String]])
        XCTAssertEqual(interfaces, [
            ["prefix": en7.cidr, "outbound": en7.outboundTag],
            ["prefix": en0.cidr, "outbound": en0.outboundTag],
            ["prefix": en6.cidr, "outbound": en6.outboundTag],
        ])
    }

    func testLocalNetworkUsesDynamicDirectBeforeReject() throws {
        let en0 = try XCTUnwrap(LocalIPv4Network(
            interface: "en0", address: 0xc0a8_0b64, mask: 0xffff_ff00
        ))
        let en6 = try XCTUnwrap(LocalIPv4Network(
            interface: "en6", address: 0xc0a8_4d64, mask: 0xffff_ff00
        ))
        XCTAssertEqual(en0.cidr, "192.168.11.0/24")
        XCTAssertTrue(en0.contains(0xc0a8_0bb9)) // 192.168.11.185
        XCTAssertFalse(en6.contains(0xc0a8_0bb9))

        let app = application(name: "Windows App", profileID: RoutingProfile.localNetwork.id)
        let configuration = RoutingConfiguration(
            profiles: [.block, .localOnly, .localNetwork], applications: [app],
            mainConfigurationJSON: mainConfiguration, defaultRoute: .localOnly
        )
        let data = try SingBoxConfigurationGenerator.data(
            for: configuration, localNetworks: [en6, en0]
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        let lan = try XCTUnwrap(outbounds.first { ($0["tag"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        XCTAssertEqual(lan["type"] as? String, "direct")
        XCTAssertNil(lan["bind_interface"])

        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let appRules = rules.filter { matches(app.executablePath, rule: $0) }
        let fallbackIndex = try XCTUnwrap(appRules.firstIndex {
            ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag
        })
        let rejectIndex = try XCTUnwrap(appRules.firstIndex { ($0["action"] as? String) == "reject" })
        XCTAssertLessThan(fallbackIndex, rejectIndex)
        XCTAssertFalse(appRules.contains { ($0["outbound"] as? String) == en0.outboundTag })

        let binary = "/opt/homebrew/bin/sing-box"
        if FileManager.default.isExecutableFile(atPath: binary) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-lan-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["check", "-c", url.path]
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            process.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(process.terminationStatus, 0, output)
        }
    }

    func testUnlistedProcessUsesDirectForPrivateAndSelectedDefaultForPublicIPv4() throws {
        let lan = try XCTUnwrap(LocalIPv4Network(interface: "en6", address: 0xc0a8_4d64,
                                                 mask: 0xffff_ff00))
        let configuration = RoutingConfiguration(mainConfigurationJSON: mainConfiguration,
                                                 defaultRoute: .outbound("proxy-us"))
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration,
                                                                        localNetworks: [lan])
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: live.policy) as? [String: Any])
        let rules = try XCTUnwrap(policy["rules"] as? [[String: Any]])
        let localRule = try XCTUnwrap(rules.firstIndex { ($0["inbound"] as? [String]) == [SingBoxConfigurationGenerator.managedInboundTag]
            && ($0["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true
            && $0["port"] == nil
            && ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        XCTAssertFalse(rules.contains { ($0["ip_cidr"] as? [String]) == [lan.cidr] &&
            $0["process_path"] == nil })
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: live.base) as? [String: Any])
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let baseRules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let proxyIndex = try XCTUnwrap(baseRules.firstIndex { ($0["outbound"] as? String) == "proxy-us" &&
            $0["ip_cidr"] == nil && ($0["inbound"] as? [String]) == [SingBoxConfigurationGenerator.managedInboundTag] })
        let baseLocalIndex = try XCTUnwrap(baseRules.firstIndex { ($0["inbound"] as? [String]) == [SingBoxConfigurationGenerator.managedInboundTag]
            && ($0["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true
            && $0["port"] == nil
            && ($0["outbound"] as? String) == SingBoxConfigurationGenerator.localDirectTag })
        XCTAssertLessThan(baseLocalIndex, proxyIndex)
        XCTAssertEqual((rules[localRule]["action"] as? String), "route")

        let blocked = RoutingConfiguration(mainConfigurationJSON: mainConfiguration, defaultRoute: .block)
        let blockedPolicy = try SingBoxConfigurationGenerator.liveConfiguration(for: blocked,
                                                                                 localNetworks: [lan]).policy
        let blockedRules = try XCTUnwrap((JSONSerialization.jsonObject(with: blockedPolicy) as? [String: Any])?["rules"] as? [[String: Any]])
        XCTAssertFalse(blockedRules.contains { ($0["ip_is_private"] as? Bool) == true &&
            $0["process_path"] == nil })
        if let binary = ProcessInfo.processInfo.environment["IPFEAT_PATCHED_SING_BOX"] {
            let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-private-base-\(UUID()).json")
            let policyURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-private-policy-\(UUID()).json")
            defer {
                try? FileManager.default.removeItem(at: baseURL)
                try? FileManager.default.removeItem(at: policyURL)
            }
            try live.base.write(to: baseURL)
            try live.policy.write(to: policyURL)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["check", "-c", baseURL.path, "--ipfeat-policy", policyURL.path]
            let output = Pipe()
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0,
                           String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
    }

    func testRedirectConfigurationPassesInstalledSingBox() throws {
        let binary = "/opt/homebrew/bin/sing-box"
        guard FileManager.default.isExecutableFile(atPath: binary) else { throw XCTSkip("sing-box is not installed") }
        let app = application(name: "Blisk", profileID: RoutingProfile.localNetwork.id)
        let data = try SingBoxConfigurationGenerator.data(for: RoutingConfiguration(
            profiles: [.block, .localOnly, .localNetwork], applications: [app],
            mainConfigurationJSON: mainConfiguration,
            redirects: [ApplicationRedirect(
                id: UUID(), applicationID: app.id, sourceDomain: "example.com", sourcePort: 443,
                targetAddress: "192.168.101.200", targetPort: 32445, enabled: true
            )]
        ))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-redirect-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["check", "-c", url.path]
        let pipe = Pipe(); process.standardError = pipe
        try process.run(); process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, output)
    }

    private var mainConfiguration: String {
        """
        {
          "dns": {"servers": [{"type": "local", "tag": "dns-default"}], "final": "dns-default"},
          "outbounds": [
            {"type": "direct", "tag": "direct"},
            {"type": "direct", "tag": "proxy-de"},
            {"type": "direct", "tag": "proxy-us"}
          ],
          "route": {
            "rules": [{"ip_is_private": true, "action": "route", "outbound": "direct"}],
            "final": "direct",
            "auto_detect_interface": true,
            "default_domain_resolver": "dns-default"
          },
          "experimental": {"cache_file": {"enabled": true}}
        }
        """
    }

    private func application(name: String, groupID: UUID? = nil, profileID: UUID?) -> RoutedApplication {
        RoutedApplication(
            id: UUID(), name: name, bundlePath: "/Applications/\(name).app",
            executablePath: "/Applications/\(name).app/Contents/MacOS/\(name)",
            bundleIdentifier: "test.\(name.lowercased())", groupID: groupID, profileID: profileID,
            enabled: true, launchAfterEngineReady: false
        )
    }

    private func root(for configuration: RoutingConfiguration) throws -> [String: Any] {
        let data = try SingBoxConfigurationGenerator.data(for: configuration)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func matches(_ path: String, rule: [String: Any]) -> Bool {
        let range = NSRange(path.startIndex..<path.endIndex, in: path)
        return (rule["process_path_regex"] as? [String] ?? []).contains { pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
            return regex.firstMatch(in: path, range: range) != nil
        }
    }
}
