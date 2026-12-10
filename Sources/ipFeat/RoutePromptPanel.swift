import AppKit
import SwiftUI

struct RoutePromptOption: Identifiable {
    let id = UUID()
    let label: String
    let route: DefaultRoute
}

struct InterceptionPromptOptions {
    var askUnknownProcesses: Bool
    var promptLocalConnections: Bool
    var controlUnattributedConnections: Bool
    var promptEveryConnection: Bool
}

enum RoutePromptDecision {
    case selected(DefaultRoute, allowLocalNetwork: Bool)
    case saveIP(DefaultRoute)
    case once(DefaultRoute, allowLocalNetwork: Bool)
    case ordinaryPolicy
    case blocked
}

@MainActor
final class RoutePromptPanel: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let title: String
    private let onDecision: (RoutePromptDecision) async throws -> Void
    private var finished = false
    private var deciding = false

    init(title: String, detail: String, processPath: String, parentPath: String?,
         applicationName: String?, isUnknown: Bool, isUnattributed: Bool = false,
         canSaveIP: Bool = false,
         options: [RoutePromptOption],
         offset: Int, onDecision: @escaping (RoutePromptDecision) async throws -> Void) {
        self.onDecision = onDecision
        self.title = title
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 450),
                        styleMask: [.titled, .closable],
                        backing: .buffered, defer: false)
        super.init()
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: RoutePromptPanelView(
            title: title, detail: detail, processPath: processPath,
            parentPath: parentPath, applicationName: applicationName,
            isUnknown: isUnknown, isUnattributed: isUnattributed, canSaveIP: canSaveIP,
            options: options,
            onSelected: { [weak self] route, local in
                self?.finish(canSaveIP ? .saveIP(route) : .selected(route, allowLocalNetwork: local))
            },
            onOnce: { [weak self] route, local in self?.finish(.once(route, allowLocalNetwork: local)) },
            onOrdinary: { [weak self] in self?.finish(.ordinaryPolicy) }
        ).environment(\.locale, AppLanguage.locale))
        panel.center()
        let origin = panel.frame.origin
        let displacement = CGFloat(offset % 8) * 28
        panel.setFrameOrigin(NSPoint(x: origin.x + displacement, y: origin.y - displacement))
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func updateWindowNumber(_ number: Int, total: Int) {
        panel.title = String(format: AppLanguage.localized("%@ · Window %ld of %ld"), title, number, total)
    }

    func dismiss() { finish(.blocked) }

    func closeAfterDecision() {
        finished = true
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        finish(.blocked)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !deciding }

    private func finish(_ decision: RoutePromptDecision) {
        guard !finished, !deciding else { return }
        deciding = true
        Task { @MainActor in
            do {
                try await onDecision(decision)
                finished = true
                panel.close()
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
                deciding = false
            }
        }
    }
}

@MainActor
final class InterceptionSetupPanel: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let onComplete: (InterceptionPromptOptions?) -> Void
    private var finished = false

    init(options: InterceptionPromptOptions, onComplete: @escaping (InterceptionPromptOptions?) -> Void) {
        self.onComplete = onComplete
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 360),
                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        panel.title = AppLanguage.localized("Connection interception")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: InterceptionSetupPanelView(
            initial: options,
            onConfirm: { [weak self] in self?.finish($0) }
        ).environment(\.locale, AppLanguage.locale))
        panel.center()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() { finish(nil) }

    func windowWillClose(_ notification: Notification) { finish(nil) }

    private func finish(_ options: InterceptionPromptOptions?) {
        guard !finished else { return }
        finished = true
        onComplete(options)
        panel.close()
    }
}

private struct InterceptionSetupPanelView: View {
    @State private var askUnknown: Bool
    @State private var controlUnattributed: Bool
    @State private var promptEvery: Bool
    let onConfirm: (InterceptionPromptOptions) -> Void

    init(initial: InterceptionPromptOptions,
         onConfirm: @escaping (InterceptionPromptOptions) -> Void) {
        _askUnknown = State(initialValue: initial.askUnknownProcesses)
        _controlUnattributed = State(initialValue: initial.controlUnattributedConnections)
        _promptEvery = State(initialValue: initial.promptEveryConnection)
        self.onConfirm = onConfirm
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose interception behavior").font(.title3.bold())
            Text("ipFeat intercepted its first IPv4 connection. These options can be changed later in sing-box settings.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Ask for routes of unlisted processes", isOn: $askUnknown)
                Toggle("Ask when macOS cannot identify the process", isOn: $controlUnattributed)
                Toggle("Show for every connection", isOn: $promptEvery)
            }
            .toggleStyle(.checkbox)
            Text("“Show for every connection” applies to public destinations. Local child commands can request a route with patch 23. sing-box and ipFeat service traffic is excluded.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Continue") {
                    onConfirm(InterceptionPromptOptions(
                        askUnknownProcesses: askUnknown,
                        promptLocalConnections: false,
                        controlUnattributedConnections: controlUnattributed,
                        promptEveryConnection: promptEvery
                    ))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

private struct RoutePromptPanelView: View {
    let title: String
    let detail: String
    let processPath: String
    let parentPath: String?
    let applicationName: String?
    let isUnknown: Bool
    let isUnattributed: Bool
    let canSaveIP: Bool
    let options: [RoutePromptOption]
    let onSelected: (DefaultRoute, Bool) -> Void
    let onOnce: (DefaultRoute, Bool) -> Void
    let onOrdinary: () -> Void

    @State private var selectedRoute: DefaultRoute = .block
    @State private var allowLocalNetwork = false
    @State private var answer = AppLanguage.localized("Click ? to ask the selected AI model what this process may be. Only the paths shown here are sent. AI never chooses the route.")
    @State private var isAsking = false
    @State private var aiTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.bold())
            Text(detail).fixedSize(horizontal: false, vertical: true)
            Text(processPath)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if let parentPath, !parentPath.isEmpty {
                Text("Parent: \(parentPath)")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack {
                Picker("Route", selection: $selectedRoute) {
                    ForEach(options) { option in
                        Text(option.label).tag(option.route)
                    }
                }
                if !isUnattributed {
                    Button {
                        askAI()
                    } label: {
                        Image(systemName: "questionmark.circle")
                    }
                    .help("Ask AI what this process may be")
                    .disabled(isAsking)
                }
                if isAsking { ProgressView().controlSize(.small) }
            }
            if (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) < 20 {
                Toggle("Allow local networks directly", isOn: $allowLocalNetwork)
            }
            if !isUnattributed {
                ScrollView {
                    Text(answer)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 112)
                .padding(8)
                .background(.quaternary.opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            HStack {
                Spacer()
                if isUnknown {
                    Button("Use configured route") { onOrdinary() }
                } else {
                    Button("Use application route") { onOrdinary() }
                        .help("Uses the application's existing local network permission")
                }
                Button("Use once") {
                    onOnce(selectedRoute, allowLocalNetwork)
                }
                if !isUnattributed || canSaveIP {
                    Button(LocalizedStringKey(canSaveIP ? "Save route for IP" : "Save route")) {
                        onSelected(selectedRoute, allowLocalNetwork)
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            Text(AppLanguage.localized(canSaveIP
                 ? ((LocalSingBoxPatch.activeRevision ?? 0) >= 22
                    ? "The saved route applies to all connections to this IP on every port."
                    : "The saved route applies to this IP on every port when macOS cannot identify the process.")
                 : isUnattributed ? "Saving IP routes requires ipFeat patch 21 or later."
                 : "Connections wait for your decision; the requesting application may time out while this window is open."))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 540)
        .onDisappear { aiTask?.cancel() }
    }

    private func askAI() {
        guard let profile = ProcessAISettings.shared.selectedProfile else {
            answer = AppLanguage.localized("Configure and select a model in Settings → AI.")
            return
        }
        isAsking = true
        answer = String(format: AppLanguage.localized("Asking %@…"), profile.name)
        aiTask = Task { @MainActor in
            do {
                let result = try await ProcessAIClient.explain(
                    processPath: processPath, parentPath: parentPath,
                    applicationName: applicationName, profile: profile
                )
                if !Task.isCancelled { answer = result }
            } catch {
                if !Task.isCancelled { answer = "AI request failed: \(error.localizedDescription)" }
            }
            isAsking = false
        }
    }
}
