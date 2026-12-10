import Foundation
import XCTest
@testable import ipFeat

final class DomainRouteRuleTests: XCTestCase {
    private let main = #"{"outbounds":[{"type":"direct","tag":"direct"},{"type":"socks","tag":"proxy","server":"203.0.113.10","server_port":1080}],"route":{"final":"proxy"}}"#

    func testPatternsMapToStandardSingBoxRules() throws {
        let suffix = DomainRouteRule(pattern: "*.blabla.eu", outboundTag: "proxy")
        let exact = DomainRouteRule(pattern: "blabla.eu", outboundTag: "direct")
        XCTAssertEqual(try suffix.matchFields()["domain_suffix"] as? [String], [".blabla.eu"])
        XCTAssertEqual(try exact.matchFields()["domain"] as? [String], ["blabla.eu"])
        XCTAssertThrowsError(try DomainRouteRule(pattern: "foo.*.com", outboundTag: "direct").matchFields())
        XCTAssertThrowsError(try DomainRouteRule(pattern: "https://example.com/page", outboundTag: "direct").matchFields())
    }

    func testLiveDomainRulesFollowRedirectsAndPrecedeIPAndApplicationProfiles() throws {
        var configuration = RoutingConfiguration(mainConfigurationJSON: main)
        let proxyProfile = RoutingProfile(name: "Proxy", outboundTag: "proxy")
        let blockedProfile = RoutingProfile.block
        configuration.profiles = [proxyProfile, blockedProfile]
        configuration.applications = [
            RoutedApplication(id: UUID(), name: "Browser", bundlePath: "/Applications/Browser.app",
                              executablePath: "/Applications/Browser.app/Contents/MacOS/Browser",
                              bundleIdentifier: nil, groupID: nil, profileID: proxyProfile.id,
                              enabled: true, launchAfterEngineReady: false),
            RoutedApplication(id: UUID(), name: "Blocked", bundlePath: "/Applications/Blocked.app",
                              executablePath: "/Applications/Blocked.app/Contents/MacOS/Blocked",
                              bundleIdentifier: nil, groupID: nil, profileID: blockedProfile.id,
                              enabled: true, launchAfterEngineReady: false)
        ]
        configuration.domainRules = [
            DomainRouteRule(pattern: "*.com", outboundTag: "direct"),
            DomainRouteRule(pattern: "*.blabla.eu", outboundTag: "proxy")
        ]
        configuration.redirects = [
            ApplicationRedirect(id: UUID(), applicationID: configuration.applications[0].id,
                                sourceDomain: "example.com", sourcePort: 443,
                                targetAddress: "192.168.1.20", targetPort: 8443, enabled: true)
        ]
        configuration.savedIPRoutes = [
            SavedIPRoute(address: "203.0.113.15", profileID: proxyProfile.id)
        ]
        let live = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration)
        XCTAssertFalse(live.policy.contains(0x0A), "The live policy must stay compact to fit the sing-box size limit")
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: live.policy) as? [String: Any])
        let rules = try XCTUnwrap(policy["rules"] as? [[String: Any]])
        func hasProcessCondition(_ rule: [String: Any]) -> Bool {
            if rule["process_path_regex"] != nil { return true }
            return (rule["rules"] as? [[String: Any]] ?? []).contains(where: hasProcessCondition)
        }
        func hasDomainSuffix(_ suffix: String, rule: [String: Any]) -> Bool {
            if (rule["domain_suffix"] as? [String])?.contains(suffix) == true { return true }
            return (rule["rules"] as? [[String: Any]] ?? []).contains { hasDomainSuffix(suffix, rule: $0) }
        }
        XCTAssertTrue(rules.contains { hasDomainSuffix(".com", rule: $0)
            && $0["outbound"] as? String == "direct" })
        let domainIndex = try XCTUnwrap(rules.firstIndex { hasDomainSuffix(".com", rule: $0) })
        let privateExclusion = try XCTUnwrap((rules[domainIndex]["rules"] as? [[String: Any]])?.first {
            ($0["ip_cidr"] as? [String])?.contains("192.168.0.0/16") == true
        })
        XCTAssertEqual(privateExclusion["invert"] as? Bool, true)
        let blockIndex = try XCTUnwrap(rules.firstIndex { $0["action"] as? String == "reject"
            && hasProcessCondition($0) })
        let appIndex = try XCTUnwrap(rules.firstIndex { hasProcessCondition($0)
            && $0["outbound"] as? String == "proxy" })
        let redirectIndex = try XCTUnwrap(rules.firstIndex { $0["override_address"] as? String == "192.168.1.20" })
        let sniffIndex = try XCTUnwrap(rules.firstIndex { $0["action"] as? String == "sniff"
            && $0["invert"] as? Bool == true })
        let personalIPIndex = try XCTUnwrap(rules.firstIndex {
            $0["ip_cidr"] as? [String] == ["203.0.113.15/32"]
        })
        let prePromptCount = try XCTUnwrap(policy["pre_prompt_rule_count"] as? Int)
        XCTAssertLessThan(blockIndex, redirectIndex)
        XCTAssertLessThan(redirectIndex, sniffIndex)
        XCTAssertLessThan(sniffIndex, domainIndex)
        XCTAssertLessThan(domainIndex, prePromptCount)
        XCTAssertEqual(prePromptCount, personalIPIndex)
        XCTAssertLessThan(personalIPIndex, appIndex)
        XCTAssertEqual(policy["prompt_bypass_domain_suffixes"] as? [String], [".com", ".blabla.eu"])
        let base = try XCTUnwrap(JSONSerialization.jsonObject(with: live.base) as? [String: Any])
        let baseRules = (base["route"] as? [String: Any])?["rules"] as? [[String: Any]] ?? []
        XCTAssertFalse(baseRules.contains { $0["domain_suffix"] != nil })
        let decoded = try JSONDecoder().decode(RoutingConfiguration.self, from: JSONEncoder().encode(configuration))
        XCTAssertEqual(decoded.domainRules, configuration.domainRules)
        if let binary = ProcessInfo.processInfo.environment["IPFEAT_PATCHED_SING_BOX"] {
            let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-domain-base-\(UUID()).json")
            let policyURL = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-domain-policy-\(UUID()).json")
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

    func testRemovingServerReassignsOrDisablesItsDomainRules() throws {
        let connection = ClientConnection(name: "Server", outboundTag: "proxy", serverIPv4: "203.0.113.10",
                                          protocolName: "socks", singBoxVersion: "1.14.4")
        var configuration = RoutingConfiguration(mainConfigurationJSON: main)
        configuration.clientConnections = [connection]
        configuration.profiles = [RoutingProfile(name: "Proxy", outboundTag: "proxy"),
                                  RoutingProfile(name: "Direct", outboundTag: "direct"), .block]
        configuration.domainRules = [DomainRouteRule(pattern: "*.example.com", outboundTag: "proxy")]
        let moved = try ClientConnectionRemoval.reroute(configuration, id: connection.id,
            replacementProfileID: configuration.profiles[1].id)
        XCTAssertEqual(moved.domainRules.first?.outboundTag, "direct")
        let blocked = try ClientConnectionRemoval.reroute(configuration, id: connection.id,
            replacementProfileID: configuration.profiles[2].id)
        XCTAssertEqual(blocked.domainRules.first?.enabled, false)
    }

    func testClientJSONCarriesSameDomainRulesAndRequiredOutbounds() throws {
        let connection = ClientConnection(name: "Server", outboundTag: "proxy", serverIPv4: "203.0.113.10",
                                          protocolName: "socks", singBoxVersion: "1.14.4")
        let rules = [DomainRouteRule(pattern: "*.com", outboundTag: "direct"),
                     DomainRouteRule(pattern: "*.blabla.eu", outboundTag: "proxy")]
        let json = try ClientQRS.androidConfiguration(connection: connection, mainJSON: main, domainRules: rules)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        XCTAssertEqual(Set(outbounds.compactMap { $0["tag"] as? String }), Set(["direct", "proxy"]))
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let routeRules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertTrue(routeRules.contains { ($0["domain_suffix"] as? [String]) == [".com"]
            && $0["outbound"] as? String == "direct" })
        XCTAssertTrue(routeRules.contains { ($0["domain_suffix"] as? [String]) == [".blabla.eu"]
            && $0["outbound"] as? String == "proxy" })
        if let binary = NewServerConfiguration.availableBinary() {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-domain-qrs-\(UUID()).json")
            defer { try? FileManager.default.removeItem(at: url) }
            try Data(json.utf8).write(to: url)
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
}
