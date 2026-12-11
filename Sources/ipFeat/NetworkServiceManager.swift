import Foundation
import ipFeatSystem

struct NetworkServiceSnapshot: Sendable {
    var networkInstalled = false
    var networkLoaded = false
    var supervisorPID: Int?
    var managedEnginePID: Int?
    var nativeEngineActive = false
    var updaterInstalled = false
    var updaterLoaded = false
    var pfConfigured = false
    var tunnelReady = false
    var tunnelInterface: String?
    var configurationPath: String?
    var externalEngines: [String] = []

    var networkHealthy: Bool { networkLoaded && supervisorPID != nil && managedEnginePID != nil && tunnelReady }
}

@MainActor
final class NetworkServiceManager: ObservableObject {
    @Published private(set) var snapshot = NetworkServiceSnapshot()
    @Published private(set) var busy = false
    @Published private(set) var message = ""

    func refresh() async {
        snapshot = await Task.detached(priority: .utility) { Self.inspect() }.value
    }

    func install(patchRevision: Int) async {
        guard LocalSingBoxPatch.availableRevisions.contains(patchRevision) else { return }
        await operate(script: "install-network-service.sh", arguments: ["--patch", String(patchRevision)])
    }
    func remove() async { await operate(script: "uninstall-network-service.sh") }

    func selectSystemEngine(native: Bool, store: RoutingStore, resolver: String, useSystemDNS: Bool) async {
        guard !busy else { return }
        if !native {
            await operate(script: "switch-system-engine.sh", arguments: ["sing-box"])
            return
        }
        do {
            let inputs = try store.nativeSystemEngineInputs(resolver: resolver, useSystemDNS: useSystemDNS)
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent("ipfeat-native-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: staging) }
            let candidate = staging.appendingPathComponent("profile.json")
            try inputs.profile.write(to: candidate, options: .atomic)
            await operate(script: "switch-system-engine.sh", arguments: ["ipfeat", candidate.path] + inputs.hashes)
        } catch {
            message = error.localizedDescription
        }
    }

    func restart() async {
        guard !busy else { return }
        busy = true
        let result = await Task.detached(priority: .userInitiated) {
            Self.runPrivileged("/bin/launchctl kickstart -k system/com.ipfeat.network")
        }.value
        message = result.output.isEmpty ? (result.success ? "Network service restarted" : "Restart failed") : result.output
        await refresh()
        busy = false
    }

    nonisolated static func readLoadedPFRules() async -> (success: Bool, output: String) {
        await Task.detached(priority: .userInitiated) {
            let command = [
                "set -e",
                "/bin/echo '--- PF status ---'",
                "/sbin/pfctl -s info",
                "/bin/echo '--- Main filter rules ---'",
                "/sbin/pfctl -s rules",
                "/bin/echo '--- ipFeat anchor: rules and counters ---'",
                "/sbin/pfctl -a com.ipfeat -vvsr 2>&1 || /bin/echo 'ipFeat anchor unavailable'",
                "/bin/echo '--- Legacy IP Informer anchor: rules and counters ---'",
                "/sbin/pfctl -a com.ipinformer -vvsr 2>&1 || /bin/echo 'Legacy anchor unavailable'"
            ].joined(separator: "; ")
            return Self.runPrivileged(command)
        }.value
    }

    private func operate(script: String, arguments: [String] = []) async {
        guard !busy else { return }
        guard let path = Bundle.main.resourceURL?.appendingPathComponent("scripts/\(script)").path,
              FileManager.default.isExecutableFile(atPath: path) else {
            message = "Service installer is missing from the application bundle"
            return
        }
        busy = true
        let result = await Task.detached(priority: .userInitiated) {
            let command = ([path] + arguments).map(Self.shellQuote).joined(separator: " ")
            return Self.runPrivileged("/bin/zsh \(command)")
        }.value
        message = result.output.isEmpty ? (result.success ? "Service operation completed" : "Service operation failed") : result.output
        await refresh()
        busy = false
    }

    private nonisolated static func inspect() -> NetworkServiceSnapshot {
        var result = NetworkServiceSnapshot()
        let networkPlist = "/Library/LaunchDaemons/com.ipfeat.network.plist"
        let updaterPlist = "/Library/LaunchDaemons/com.ipfeat.updater.plist"
        result.networkInstalled = FileManager.default.fileExists(atPath: networkPlist)
        result.updaterInstalled = FileManager.default.fileExists(atPath: updaterPlist)
        result.pfConfigured = hasPersistentPFRules()
        var managedBinaryPath: String?
        if let data = try? Data(contentsOf: URL(fileURLWithPath: networkPlist)),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let arguments = plist["ProgramArguments"] as? [String], arguments.count > 2 {
            managedBinaryPath = arguments[1]
            result.configurationPath = arguments[2]
        }
        let network = run("/bin/launchctl", ["print", "system/com.ipfeat.network"])
        result.networkLoaded = network.success
        result.supervisorPID = launchdPID(network.output)
        result.updaterLoaded = run("/bin/launchctl", ["print", "system/com.ipfeat.updater"]).success
        result.tunnelInterface = ManagedTunnel.interfaceName()
        result.tunnelReady = result.tunnelInterface != nil

        if let supervisorPID = result.supervisorPID, let managedBinaryPath {
            let children = run("/usr/bin/pgrep", ["-P", String(supervisorPID)])
            for pidLine in children.output.split(separator: "\n") {
                guard let pid = Int(pidLine.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
                let details = run("/bin/ps", ["-p", String(pid), "-o", "ppid=", "-o", "command="])
                guard let parsed = processDetails(details.output), parsed.parent == supervisorPID else { continue }
                let native = parsed.command.hasPrefix("/Library/Application Support/ipFeat/native-engine/ipfeat-engine tunnel ")
                guard native || isManagedEngineCommand(parsed.command, expectedPath: managedBinaryPath) else { continue }
                result.managedEnginePID = pid
                result.nativeEngineActive = native
                break
            }
        }

        let processes = run("/usr/bin/pgrep", ["-x", "sing-box"])
        for pidLine in processes.output.split(separator: "\n") {
            guard let pid = Int(pidLine.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            if pid == result.managedEnginePID { continue }
            let details = run("/bin/ps", ["-p", String(pid), "-o", "ppid=", "-o", "command="])
            guard let parsed = processDetails(details.output) else { continue }
            result.externalEngines.append("PID \(pid) · \(parsed.command)")
        }
        return result
    }

    private nonisolated static func hasPersistentPFRules() -> Bool {
        let anchorPaths = ["/etc/pf.anchors/com.ipfeat", "/etc/pf.anchors/com.ipinformer"]
        if anchorPaths.contains(where: FileManager.default.fileExists(atPath:)) { return true }
        guard let main = try? String(contentsOfFile: "/etc/pf.conf", encoding: .utf8) else { return false }
        return main.split(separator: "\n").contains { line in
            let normalized = line.trimmingCharacters(in: .whitespaces)
            return normalized == "anchor \"com.ipfeat\""
                || normalized == "load anchor \"com.ipfeat\" from \"/etc/pf.anchors/com.ipfeat\""
                || normalized == "anchor \"com.ipinformer\""
                || normalized == "load anchor \"com.ipinformer\" from \"/etc/pf.anchors/com.ipinformer\""
        }
    }

    private nonisolated static func processDetails(_ output: String) -> (parent: Int, command: String)? {
        let words = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard words.count == 2, let parent = Int(words[0]) else { return nil }
        return (parent, String(words[1]))
    }

    nonisolated static func isManagedEngineCommand(_ command: String, expectedPath: String) -> Bool {
        let resolved = URL(fileURLWithPath: expectedPath).resolvingSymlinksInPath().path
        return [expectedPath, resolved].contains { path in
            command == path + " run" || command.hasPrefix(path + " run ")
        }
    }

    private nonisolated static func launchdPID(_ output: String) -> Int? {
        guard let match = output.range(of: #"(?m)^\s*pid = ([0-9]+)\s*$"#, options: .regularExpression) else { return nil }
        return Int(output[match].split(separator: "=").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    private nonisolated static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static func runPrivileged(_ command: String) -> (success: Bool, output: String) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return run("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
    }

    private nonisolated static func run(_ path: String, _ arguments: [String]) -> (success: Bool, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            process.waitUntilExit()
            return (process.terminationStatus == 0, output)
        } catch { return (false, error.localizedDescription) }
    }
}
