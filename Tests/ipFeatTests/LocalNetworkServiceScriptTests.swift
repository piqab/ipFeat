import Foundation
import XCTest

final class LocalNetworkServiceScriptTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testUninstallRemovesPersistentPFRulesBeforeDeletingServices() throws {
        let script = try String(contentsOf: repositoryRoot.appendingPathComponent("scripts/uninstall-network-service.sh"))
        XCTAssertTrue(script.contains("pfctl -nf \"$PF_NEXT\""))
        XCTAssertTrue(script.contains("pfctl -f \"$PF_MAIN\""))
        XCTAssertTrue(script.contains("rm -f \"$PF_ANCHOR\" \"$LEGACY_PF_ANCHOR\""))
        XCTAssertTrue(script.contains("anchor[[:space:]]+\"com\\.(ipfeat|ipinformer)\""))
        XCTAssertTrue(script.contains("PF_COMMITTED=true"))
        XCTAssertFalse(script.contains("anchor declaration remains"))
    }

    func testEmergencyRecoveryCannotReloadKillSwitchAtNextPFReload() throws {
        let script = try String(contentsOf: repositoryRoot.appendingPathComponent("scripts/service/ipfeat-recover.sh"))
        XCTAssertTrue(script.contains("pfctl -nf \"$PF_NEXT\""))
        XCTAssertTrue(script.contains("pfctl -f \"$PF_MAIN\""))
        XCTAssertTrue(script.contains("rm -f \"$PF_ANCHOR\" \"$LEGACY_PF_ANCHOR\""))
        XCTAssertTrue(script.contains("/Library/LaunchDaemons/$LABEL.plist"))
    }

    func testManagedTunIsDiscoveredAndRenderedIntoPFInsteadOfHardCoded() throws {
        let service = repositoryRoot.appendingPathComponent("scripts/service")
        let template = try String(contentsOf: service.appendingPathComponent("com.ipfeat.pf"))
        let bootstrap = try String(contentsOf: service.appendingPathComponent("com.ipfeat-bootstrap.pf"))
        let supervisor = try String(contentsOf: service.appendingPathComponent("ipfeat-supervisor.sh"))
        let installer = try String(contentsOf: repositoryRoot.appendingPathComponent("scripts/install-network-service.sh"))

        XCTAssertTrue(template.contains("__TUN_INTERFACE__"))
        XCTAssertFalse(template.contains("utun100"))
        let workingRules = [
            "pass quick on lo0 all",
            "pass out quick on ! __TUN_INTERFACE__ route-to (__TUN_INTERFACE__ 172.19.0.1) inet proto { tcp udp } from any to { 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 } user >= 500",
            "pass out quick on __TUN_INTERFACE__ all user >= 500"
        ]
        XCTAssertEqual(template.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init), workingRules)
        XCTAssertEqual(bootstrap.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init),
                       [workingRules[0]])
        XCTAssertFalse(supervisor.contains("_ipfeat_engine"))
        XCTAssertFalse(installer.contains("_ipfeat_engine"))
        XCTAssertTrue(supervisor.contains("managed_tuns"))
        XCTAssertTrue(supervisor.contains("discover_managed_tun"))
        XCTAssertTrue(supervisor.contains("tun-interface"))
        XCTAssertTrue(supervisor.contains("configure_tun_anchor"))
        XCTAssertFalse(supervisor.contains("utun100"))
        XCTAssertTrue(installer.contains("TUN_STATE"))
        XCTAssertFalse(installer.contains("utun100"))
    }
}
