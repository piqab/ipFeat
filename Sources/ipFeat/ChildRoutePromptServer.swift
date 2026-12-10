import AppKit
import Combine
import Darwin
import Foundation

/// Receives a bounded, local request from the patched sing-box process.
@MainActor
final class ChildRoutePromptServer {
    private struct QueuedPrompt {
        let id: UUID
        let request: Request
        let complete: (String?, Bool) -> Void
    }

    private struct ChildPromptKey: Hashable {
        let parentID: String?
        let commandPath: String
        let isLocal: Bool

        init?(_ request: Request) {
            guard request.every_connection != true, !request.command_path.isEmpty else { return nil }
            switch request.kind {
            case "child":
                guard let id = request.application_id else { return nil }
                parentID = id
            case "shared_child", "local":
                parentID = nil
            default:
                return nil
            }
            commandPath = request.command_path
            isLocal = request.local_destination == true
        }

        func matchesSavedRoute(_ other: Self) -> Bool {
            parentID == other.parentID && commandPath == other.commandPath && isLocal == other.isLocal
        }
    }

    private struct Request: Decodable {
        let id: String
        let kind: String?
        let application_id: String?
        let application_name: String?
        let command_path: String
        let parent_path: String?
        let destination: String?
        let local_destination: Bool?
        let local_decision: Bool?
        let every_connection: Bool?
        let native_system: Bool?
        let available_routes: [String]?

        var isUnattributed: Bool {
            kind == "unattributed" || kind == "local_unattributed" || kind == "every_unattributed"
        }
    }

    private struct Reply: Encodable {
        let id: String
        let route: String
        let use_default: Bool
        let allow_local_network: Bool
    }

    private let store: RoutingStore
    private let path: String
    private let queue = DispatchQueue(label: "local.ipfeat.child-route")
    private var activePanels: [UUID: RoutePromptPanel] = [:]
    private var routeWindowOrder: [UUID] = []
    private var activeSetupPanels: [UUID: InterceptionSetupPanel] = [:]
    private var queuedPrompts: [QueuedPrompt] = []
    private var activeQueuedPrompt: QueuedPrompt?
    private var activeQueuedPanelID: UUID?
    private var childReplies: [ChildPromptKey: [(String, Bool) -> Void]] = [:]
    private var childPanelIDs: [ChildPromptKey: UUID] = [:]
    private let replyQueue = DispatchQueue(label: "local.ipfeat.child-route.replies")
    private var source: DispatchSourceRead?
    private var configurationUpdates: AnyCancellable?
    var onPromptVisibilityChanged: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var hasActivePanels: Bool { !activePanels.isEmpty || !activeSetupPanels.isEmpty }

    init(store: RoutingStore) {
        self.store = store
        self.path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ipFeat/child-route.sock").path
    }

    func start() {
        guard source == nil else { return }
        guard path.utf8.count < MemoryLayout<sockaddr_un>.size - 2 else {
            reportFailure("The route prompt socket path is too long.")
            return
        }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            reportFailure("Cannot create the route prompt directory: \(error.localizedDescription)")
            return
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           attributes[.type] as? FileAttributeType == .typeSocket {
            try? FileManager.default.removeItem(atPath: path)
        }
        guard !FileManager.default.fileExists(atPath: path) else {
            reportFailure("A non-socket file blocks the route prompt channel.")
            return
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            reportFailure("Cannot create the route prompt socket (errno \(errno)).")
            return
        }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            let code = errno
            Darwin.close(fd)
            reportFailure("Cannot start the route prompt listener (errno \(code)).")
            return
        }
        _ = Darwin.chmod(path, 0o600)
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setEventHandler { [weak self] in
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else {
                Task { @MainActor [weak self] in self?.reportFailure("Cannot accept a route prompt request (errno \(errno)).") }
                return
            }
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard Darwin.getpeereid(client, &peerUID, &peerGID) == 0,
                  peerUID == 0 || peerUID == Darwin.getuid() else {
                Darwin.close(client)
                Task { @MainActor [weak self] in self?.reportFailure("A route prompt request failed its peer identity check.") }
                return
            }
            // A route panel may stay open indefinitely. Accept each client
            // independently so one decision cannot delay another prompt.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { Darwin.close(client); return }
                self.handle(client, peerUID: peerUID)
            }
        }
        readSource.setCancelHandler { Darwin.close(fd) }
        source = readSource
        readSource.resume()
        configurationUpdates = store.$configuration
            .map(\.controlUnattributedConnections)
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard !enabled else { return }
                Task { @MainActor [weak self] in self?.closeDisabledUnattributedPrompts() }
            }
    }

    func stop() {
        configurationUpdates?.cancel()
        configurationUpdates = nil
        source?.cancel()
        source = nil
        for panel in Array(activePanels.values) { panel.dismiss() }
        for panel in Array(activeSetupPanels.values) { panel.dismiss() }
        let queued = queuedPrompts
        queuedPrompts.removeAll()
        for item in queued { item.complete("reject", false) }
        try? FileManager.default.removeItem(atPath: path)
    }

    nonisolated private func handle(_ fd: Int32, peerUID: uid_t) {
        var awaitingDecision = false
        defer { if !awaitingDecision { Darwin.close(fd) } }
        var noSIGPIPE: Int32 = 1
        _ = withUnsafePointer(to: &noSIGPIPE) { pointer in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, pointer, socklen_t(MemoryLayout<Int32>.size))
        }
        var timeout = timeval(tv_sec: 20, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { pointer in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, pointer, socklen_t(MemoryLayout<timeval>.size))
        }
        var input = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while input.count < 4096 {
            let readCount = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard readCount > 0 else {
                Task { @MainActor [weak self] in self?.reportFailure("The route prompt request could not be read.") }
                return
            }
            input.append(contentsOf: buffer.prefix(readCount))
            if input.contains(0x0a) { break }
        }
        guard let request = try? JSONDecoder().decode(Request.self, from: input) else {
            Task { @MainActor [weak self] in self?.reportFailure("The route prompt request is invalid.") }
            return
        }
        guard request.kind != "policy_applied" else { return }
        guard request.native_system != true || peerUID == 0 else { return }
        awaitingDecision = true
        Task { @MainActor [weak self] in
            guard let self else { Darwin.close(fd); return }
            let id = UUID()
            let watcher = self.watchUnattributedRequest(request, id: id, fd: fd)
            var answered = false
            self.presentPrompt(request, id: id) { [weak self] route, local in
                guard !answered else { return }
                answered = true
                watcher?.cancel()
                guard let self, let route else { Darwin.close(fd); return }
                self.replyQueue.async {
                    self.sendReply(fd, id: request.id, route: route, localPermission: local)
                }
            }
        }
    }

    private func watchUnattributedRequest(_ request: Request, id: UUID, fd: Int32) -> DispatchSourceRead? {
        guard request.isUnattributed else { return nil }
        let observer = Darwin.dup(fd)
        guard observer >= 0 else { return nil }
        let notification = DispatchSemaphore(value: 1)
        let watcher = DispatchSource.makeReadSource(fileDescriptor: observer, queue: queue)
        watcher.setCancelHandler { Darwin.close(observer) }
        watcher.setEventHandler { [weak self] in
            guard notification.wait(timeout: .now()) == .success else { return }
            var byte: UInt8 = 0
            let result = Darwin.recv(observer, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            if result < 0 && (errno == EAGAIN || errno == EINTR) {
                notification.signal()
                return
            }
            Task { @MainActor [weak self] in self?.discardDisconnectedPrompt(id) }
        }
        watcher.resume()
        return watcher
    }

    nonisolated private func sendReply(_ fd: Int32, id: String, route: String, localPermission: Bool) {
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { pointer in
            Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, pointer, socklen_t(MemoryLayout<timeval>.size))
        }
        let useDefault = route == "\u{0}policy"
        guard let data = try? JSONEncoder().encode(Reply(id: id, route: useDefault ? "" : route,
                                                         use_default: useDefault,
                                                         allow_local_network: localPermission)) else { return }
        var reply = data
        reply.append(0x0a)
        let written = reply.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if written != reply.count {
            Task { @MainActor [weak self] in self?.reportFailure("The route prompt decision could not be returned to sing-box.") }
        }
    }

    private func reportFailure(_ message: String) { onFailure?(message) }

    private func presentPrompt(_ request: Request, id: UUID, complete: @escaping (String?, Bool) -> Void) {
        if request.isUnattributed, !store.configuration.controlUnattributedConnections {
            complete("\u{0}policy", false)
            return
        }
        if request.kind == "setup" {
            presentInitialSetup(native: request.native_system == true) { complete($0, $1) }
            return
        }
        if let key = ChildPromptKey(request) {
            if childReplies[key] != nil {
                childReplies[key, default: []].append { complete($0, $1) }
                return
            }
            childReplies[key] = [{ complete($0, $1) }]
            presentRoutePrompt(request, childKey: key) { [weak self] route, local in
                self?.completeChildPrompt(key, route: route, local: local)
            }
            return
        }
        queuedPrompts.append(QueuedPrompt(id: id, request: request, complete: complete))
        presentNextQueuedPrompt()
    }

    private func completeChildPrompt(_ key: ChildPromptKey, route: String, local: Bool) {
        let replies = childReplies.removeValue(forKey: key) ?? []
        if let id = childPanelIDs.removeValue(forKey: key), let panel = removeRoutePanel(id) {
            panel.closeAfterDecision()
        }
        for reply in replies { reply(route, local) }
        onPromptVisibilityChanged?()
    }

    @discardableResult
    private func removeRoutePanel(_ id: UUID) -> RoutePromptPanel? {
        guard let panel = activePanels.removeValue(forKey: id) else { return nil }
        routeWindowOrder.removeAll { $0 == id }
        updateRouteWindowNumbers()
        return panel
    }

    private func updateRouteWindowNumbers() {
        for (index, id) in routeWindowOrder.enumerated() {
            activePanels[id]?.updateWindowNumber(index + 1, total: routeWindowOrder.count)
        }
    }

    private func presentNextQueuedPrompt() {
        guard activeQueuedPrompt == nil, !queuedPrompts.isEmpty else { return }
        let item = queuedPrompts.removeFirst()
        activeQueuedPrompt = item
        presentRoutePrompt(item.request, queuedID: item.id) { [weak self] route, local in
            guard let self, self.activeQueuedPrompt?.id == item.id else { return }
            item.complete(route, local)
            self.activeQueuedPrompt = nil
            self.activeQueuedPanelID = nil
            self.presentNextQueuedPrompt()
        }
    }

    private func closeDisabledUnattributedPrompts() {
        guard !store.configuration.controlUnattributedConnections else { return }
        let disabled = queuedPrompts.filter { $0.request.isUnattributed }
        queuedPrompts.removeAll { $0.request.isUnattributed }
        for item in disabled { item.complete("\u{0}policy", false) }
        if let item = activeQueuedPrompt, item.request.isUnattributed {
            discardPrompt(item.id, route: "\u{0}policy")
        }
    }

    private func discardDisconnectedPrompt(_ id: UUID) {
        discardPrompt(id, route: nil)
    }

    private func discardPrompt(_ id: UUID, route: String?) {
        if let item = activeQueuedPrompt, item.id == id {
            activeQueuedPrompt = nil
            if let panelID = activeQueuedPanelID {
                removeRoutePanel(panelID)?.closeAfterDecision()
            }
            activeQueuedPanelID = nil
            item.complete(route, false)
            onPromptVisibilityChanged?()
            presentNextQueuedPrompt()
        } else if let index = queuedPrompts.firstIndex(where: { $0.id == id }) {
            queuedPrompts.remove(at: index).complete(route, false)
        }
    }

    private func presentRoutePrompt(_ request: Request, childKey: ChildPromptKey? = nil,
                                    queuedID: UUID? = nil,
                                    complete: @escaping (String, Bool) -> Void) {
        let isGenericEvery = request.kind == "every" || request.kind == "every_unattributed"
        let isEvery = isGenericEvery || request.every_connection == true
        let isSharedChild = request.kind == "shared_child"
        let isLocalChild = (request.kind == "child" || isSharedChild) && request.local_destination == true
        let isUnattributed = request.isUnattributed
        let native = request.native_system == true
        let destinationIP = isUnattributed && (native || (LocalSingBoxPatch.activeRevision ?? 0) >= 21)
            ? request.destination?.split(separator: ":", maxSplits: 1).first.map(String.init)
                .flatMap { SavedIPRoute.isIPv4($0) ? $0 : nil }
            : nil
        let savedIPRoute = destinationIP.flatMap(store.savedIPRoute(for:))
        if !isEvery, let savedIPRoute {
            complete(Self.routeString(for: .saveIP(savedIPRoute)), false)
            return
        }
        guard isUnattributed || !request.command_path.isEmpty else { complete("reject", false); return }
        let isUnknown = request.kind == "unknown" || request.kind == "local" || isGenericEvery
        let appID = request.application_id.flatMap(UUID.init(uuidString:))
        let application = appID.flatMap { id in
            store.configuration.applications.first(where: {
                $0.id == id && $0.enabled && $0.askChildCommands != isSharedChild
            })
        }
        let savedProcess = appID.flatMap { id in
            store.configuration.savedProcessRoutes.first(where: {
                $0.id == id && $0.enabled && $0.askChildCommands != isSharedChild
            })
        }
        guard isUnknown || isUnattributed || application != nil || savedProcess != nil else {
            complete("reject", false)
            return
        }
        let separateLocal = request.local_decision == true
        if separateLocal, !isUnattributed {
            let localParentID = request.kind == "child" ? appID : nil
            let permission = LocalNetworkPermission(parentID: localParentID, executablePath: request.command_path)
            if store.configuration.localNetworkPermissions.contains(permission) {
                complete(SingBoxConfigurationGenerator.localDirectTag, true)
                return
            }
        }
        if !separateLocal, !isEvery, request.kind == "child", let appID {
            let executable = URL(fileURLWithPath: request.command_path).standardizedFileURL.resolvingSymlinksInPath()
            if let saved = store.configuration.childCommandChoices.first(where: {
                $0.applicationID == appID &&
                    URL(fileURLWithPath: $0.executablePath).standardizedFileURL.resolvingSymlinksInPath() == executable
            }) {
                complete(Self.routeString(for: .selected(saved.route, allowLocalNetwork: false)), false)
                return
            }
        }
        let parentName = application?.name ?? request.application_name ?? savedProcess.map {
            URL(fileURLWithPath: $0.executablePath).lastPathComponent
        } ?? AppLanguage.localized("an application")
        let processName = isUnattributed ? AppLanguage.localized("Unidentified process")
            : URL(fileURLWithPath: request.command_path).lastPathComponent
        let immediateParentName = request.parent_path.map { URL(fileURLWithPath: $0).lastPathComponent }
        let title = AppLanguage.localized(request.kind == "local" || isLocalChild ? "Route for a local connection"
                                          : isUnattributed ? "Unidentified IPv4 connection"
                                          : isEvery ? "Route for every connection"
                                          : isUnknown ? "Route for an unlisted process" : "Child command route")
        let detail = separateLocal && !isUnattributed
            ? String(format: AppLanguage.localized("%@ opened a local connection to %@. Saving local access keeps the Internet route."), processName,
                     request.destination ?? AppLanguage.localized("Unknown destination"))
            : request.kind == "local"
            ? String(format: AppLanguage.localized("%@ opened a local connection to %@. Saving adds this command to the shared list."),
                     processName, request.destination ?? AppLanguage.localized("Unknown destination"))
            : isSharedChild
            ? String(format: AppLanguage.localized("%@ from %@ connected to %@. Saving adds this command to the shared list."),
                     processName, parentName, request.destination ?? AppLanguage.localized("Unknown destination"))
            : isLocalChild
            ? String(format: AppLanguage.localized("%@ from %@ opened a local connection to %@. Saving sets the route for this command when launched from the same application."),
                     processName, parentName, request.destination ?? AppLanguage.localized("Unknown destination"))
            : isUnattributed
            ? AppLanguage.localized("macOS did not identify the owning process. Choose a route for the destination.")
            : isUnknown
            ? String(format: AppLanguage.localized("%@ opened an IPv4 connection. Choose a route and whether to allow local networks."), processName)
            : String(format: AppLanguage.localized("%@ opened an IPv4 connection from %@%@. Choose its route."),
                     processName, parentName,
                     immediateParentName.map { String(format: AppLanguage.localized(" through %@"), $0) } ?? "")
        var options = store.outboundTags.filter { !native || request.available_routes?.contains($0) == true }.map {
            RoutePromptOption(label: store.configuration.outboundDisplayName(for: $0), route: .outbound($0))
        } + [RoutePromptOption(label: RoutingProfile.block.displayName, route: .block)]
        if separateLocal || isLocalChild || request.kind == "local" {
            let direct = store.outboundTags.contains("direct") ? "direct" : SingBoxConfigurationGenerator.localDirectTag
            options = [
                RoutePromptOption(label: AppLanguage.localized("Direct local route"), route: .outbound(direct)),
                RoutePromptOption(label: RoutingProfile.block.displayName, route: .block)
            ]
        } else if savedIPRoute == .localOnly {
            options.append(RoutePromptOption(label: AppLanguage.localized("This Mac only"), route: .localOnly))
        }
        let id = UUID()
        let panel = RoutePromptPanel(
            title: title, detail: detail, processPath: isUnattributed
                ? (request.destination ?? AppLanguage.localized("Unknown destination")) : request.command_path,
            parentPath: request.parent_path, applicationName: parentName,
            isUnknown: isUnknown || isUnattributed || isSharedChild, isUnattributed: isUnattributed,
            canSaveIP: destinationIP != nil,
            options: options, offset: activePanels.count
        ) { [weak self] decision in
            guard let self else { complete("reject", false); return }
            let save = {
                if case .saveIP(let route) = decision, let destinationIP {
                    try self.store.saveIPRoute(destinationIP, route: route, nativeSystem: native)
                }
                if case .selected(let selected, let allowLocal) = decision {
                    let parentID = isUnknown || isSharedChild ? nil : appID
                    if separateLocal, case .outbound = selected {
                        try self.store.setLocalNetworkAccess(true, executablePath: request.command_path, parentID: parentID)
                    } else {
                        try self.store.savePromptRoute(applicationID: parentID, executablePath: request.command_path,
                                                       route: selected, allowLocalNetwork: allowLocal,
                                                       forceSharedProcess: isSharedChild || (!separateLocal && request.kind == "local"))
                    }
                }
            }
            switch decision {
            case .saveIP, .selected:
                if native { try await self.store.saveNativePrompt(save) } else { try save() }
            default: break
            }
            if case .selected = decision {
                if let childKey {
                    // A saved choice applies to this command's other pending destinations.
                    let matchingKeys = self.childReplies.keys.filter { $0 != childKey && $0.matchesSavedRoute(childKey) }
                    for key in matchingKeys {
                        self.completeChildPrompt(key, route: Self.routeString(for: decision),
                                                 local: Self.allowsLocalNetwork(decision))
                    }
                }
                // Apply a permanent choice to matching requests that arrived before it was saved.
                let duplicates = self.queuedPrompts.filter {
                    !isEvery && $0.request.every_connection != true &&
                        $0.request.command_path == request.command_path &&
                        $0.request.kind == request.kind &&
                        $0.request.local_destination == request.local_destination &&
                        (isSharedChild || $0.request.application_id == request.application_id)
                }
                let ids = Set(duplicates.map(\.id))
                self.queuedPrompts.removeAll { ids.contains($0.id) }
                for duplicate in duplicates {
                    duplicate.complete(Self.routeString(for: decision), Self.allowsLocalNetwork(decision))
                }
            }
            self.removeRoutePanel(id)
            DispatchQueue.main.async { [weak self] in self?.onPromptVisibilityChanged?() }
            complete(Self.routeString(for: decision), Self.allowsLocalNetwork(decision))
        }
        activePanels[id] = panel
        if queuedID != nil { activeQueuedPanelID = id }
        routeWindowOrder.append(id)
        updateRouteWindowNumbers()
        if let childKey { childPanelIDs[childKey] = id }
        onPromptVisibilityChanged?()
        panel.show()
    }

    private func presentInitialSetup(native: Bool, complete: @escaping (String, Bool) -> Void) {
        if store.configuration.interceptionPromptConfigured {
            complete("\u{0}policy", false)
            return
        }
        let id = UUID()
        let configuration = store.configuration
        let panel = InterceptionSetupPanel(options: InterceptionPromptOptions(
            askUnknownProcesses: configuration.askUnknownProcesses,
            promptLocalConnections: configuration.promptLocalIPv4Connections,
            controlUnattributedConnections: configuration.controlUnattributedConnections,
            promptEveryConnection: configuration.promptEveryConnection
        )) { [weak self] options in
            guard let self else { complete("reject", false); return }
            self.activeSetupPanels.removeValue(forKey: id)
            self.onPromptVisibilityChanged?()
            guard let options else { complete("reject", false); return }
            let save = {
                self.store.completeInterceptionPromptSetup(
                    askUnknown: options.askUnknownProcesses,
                    promptLocal: options.promptLocalConnections,
                    controlUnattributed: options.controlUnattributedConnections,
                    promptEvery: options.promptEveryConnection
                )
            }
            if native {
                Task { @MainActor in
                    do {
                        try await self.store.saveNativePrompt(save)
                        complete("\u{0}policy", false)
                    } catch {
                        self.reportFailure(error.localizedDescription)
                        complete("reject", false)
                    }
                }
            } else {
                save()
                complete("\u{0}policy", false)
            }
        }
        activeSetupPanels[id] = panel
        onPromptVisibilityChanged?()
        panel.show()
    }

    private static func routeString(for decision: RoutePromptDecision) -> String {
        switch decision {
        case .ordinaryPolicy: return "\u{0}policy"
        case .blocked: return "reject"
        case .selected(let route, _), .once(let route, _), .saveIP(let route):
            switch route {
            case .outbound(let tag): return tag
            case .localOnly, .block: return "reject"
            }
        }
    }

    private static func allowsLocalNetwork(_ decision: RoutePromptDecision) -> Bool {
        switch decision {
        case .selected(_, let allowed), .once(_, let allowed): allowed
        case .ordinaryPolicy, .blocked, .saveIP: false
        }
    }
}
