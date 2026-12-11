import Foundation
import XCTest
@testable import ipFeat

final class NativeSystemConfigurationTests: XCTestCase {
    func testNativeSystemUsesGeneratedLiveRules() throws {
        let application = RoutedApplication(
            id: UUID(), name: "Blocked", bundlePath: "/Applications/Blocked.app", executablePath: "/blocked",
            bundleIdentifier: nil, groupID: nil, profileID: RoutingProfile.block.id,
            enabled: true, launchAfterEngineReady: false
        )
        var configuration = RoutingConfiguration(profiles: [RoutingProfile.block], applications: [application],
                                                 defaultRoute: .outbound("direct"))
        configuration.domainRules = [DomainRouteRule(pattern: "*.example.com", outboundTag: "direct")]
        configuration.savedIPRoutes = [SavedIPRoute(address: "192.0.2.10", profileID: RoutingProfile.block.id)]
        configuration.promptEveryConnection = true
        let data = try NativeSystemConfiguration.profile(for: configuration, resolver: "192.0.2.53")
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(document["dns"] as? String, "192.0.2.53:53")
        let policy = try SingBoxConfigurationGenerator.liveConfiguration(for: configuration).policy
        let live = try XCTUnwrap(JSONSerialization.jsonObject(with: policy) as? [String: Any])
        XCTAssertEqual(document["prompt_socket"] as? String, live["socket_path"] as? String)
        XCTAssertEqual(live["prompt_every_connection"] as? Bool, true)
        XCTAssertEqual(live["priority_block_count"] as? Int, 2)

        if let binary = ProcessInfo.processInfo.environment["IPFEAT_NATIVE_ENGINE"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let profileFile = directory.appendingPathComponent("profile.json")
            let policyFile = directory.appendingPathComponent("policy.json")
            try data.write(to: profileFile)
            try policy.write(to: policyFile)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["tunnel", "-profile", profileFile.path, "-policy", policyFile.path, "-check"]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
    }

    func testSystemModeRefusesUnconvertedImportedPolicies() {
        let configuration = RoutingConfiguration(
            mainConfigurationJSON: #"{"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct","rules":[{"action":"reject","ip_cidr":["192.0.2.10/32"]}]}}"#,
            defaultRoute: .outbound("direct")
        )
        XCTAssertThrowsError(try NativeSystemConfiguration.profile(for: configuration, resolver: "192.0.2.53"))
    }
}
