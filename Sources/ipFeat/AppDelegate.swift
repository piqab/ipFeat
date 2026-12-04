import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    lazy var routingStore = RoutingStore()
    private lazy var childRoutePromptServer = ChildRoutePromptServer(store: routingStore)
    private var statusItem: NSStatusItem?
    private let statusPopover = NSPopover()
    private var settingsWindow: NSWindow?
    private var lastPromptFailure: (message: String, date: Date)?
    private var promptFailureLogOffset: UInt64 = 0
    private var promptFailureLogTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        createStatusItem()
        routingStore.startNetworkTopologyMonitoring()
        childRoutePromptServer.onPromptVisibilityChanged = { [weak self] in
            self?.updateActivationPolicy()
        }
        childRoutePromptServer.onFailure = { [weak self] message in
            self?.showPromptChannelFailure(message)
        }
        childRoutePromptServer.start()
        startPromptFailureLogMonitoring()
        let hasEngine = [
            "/Library/Application Support/ipFeat/engines/current",
            "/opt/homebrew/bin/sing-box", "/usr/local/bin/sing-box"
        ].contains { FileManager.default.isExecutableFile(atPath: $0) }
        if !hasEngine { showSettings(initialTab: 2) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        routingStore.stopNetworkTopologyMonitoring()
        childRoutePromptServer.stop()
        promptFailureLogTimer?.invalidate()
        promptFailureLogTimer = nil
    }

    private func createStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = menuBarIcon()
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = "ipFeat"
        item.button?.target = self
        item.button?.action = #selector(toggleStatusPopover)
        statusPopover.behavior = .transient
        statusItem = item
    }

    private func menuBarIcon() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "StatusIcon", withExtension: "png"),
              let image = NSImage(contentsOf: url) else {
            return NSImage(systemSymbolName: "point.3.connected.trianglepath.dotted", accessibilityDescription: "ipFeat")
        }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }

    @objc private func toggleStatusPopover() {
        guard let button = statusItem?.button else { return }
        if statusPopover.isShown {
            statusPopover.performClose(nil)
            return
        }
        let visibleApps = routingStore.configuration.applications.filter {
            $0.bundleIdentifier != RoutingStore.selfBundleIdentifier
        }
        let groupIDs = Set(routingStore.configuration.groups.map(\.id))
        let nonEmptyGroups = routingStore.configuration.groups.filter { group in
            visibleApps.contains(where: { $0.groupID == group.id })
        }.count
        let hasUngrouped = visibleApps.contains { application in
            guard let id = application.groupID else { return true }
            return !groupIDs.contains(id)
        }
        let rowCount = nonEmptyGroups + (hasUngrouped ? 1 : 0)
        let content = MenuBarPopoverView(
            store: routingStore,
            openSettings: { [weak self] in self?.openSettings() },
            addApplications: { [weak self] groupID in self?.chooseApplications(toGroup: groupID) },
            quit: { NSApp.terminate(nil) },
            close: { [weak self] in self?.statusPopover.performClose(nil) }
        )
        statusPopover.contentViewController = NSHostingController(rootView: content.environment(\.locale, AppLanguage.locale))
        statusPopover.contentSize = NSSize(width: 340, height: MenuBarPopoverView.preferredHeight(rowCount: rowCount))
        statusPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func openSettings() {
        showSettings(initialTab: 0)
    }

    private func chooseApplications(toGroup groupID: UUID?) {
        statusPopover.performClose(nil)
        NSApp.setActivationPolicy(.regular)
        defer { updateActivationPolicy() }
        let panel = NSOpenPanel()
        panel.title = AppLanguage.localized("Выберите программы")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        let errors = routingStore.addApplications(at: panel.urls, toGroup: groupID)
        if !errors.isEmpty {
            let alert = NSAlert()
            alert.messageText = AppLanguage.localized("Не удалось добавить некоторые программы")
            alert.informativeText = errors.joined(separator: "\n")
            alert.runModal()
        }
    }

    private func showSettings(initialTab: Int) {
        NSApp.setActivationPolicy(.regular)
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let content = SettingsView(routingStore: routingStore, initialTab: initialTab)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = AppLanguage.localized("Настройки ipFeat")
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 820, height: 620))
        window.center()
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func updateActivationPolicy() {
        let hasVisibleSettings = settingsWindow?.isVisible == true
        let hasVisiblePrompts = childRoutePromptServer.hasActivePanels
        NSApp.setActivationPolicy(hasVisibleSettings || hasVisiblePrompts ? .regular : .accessory)
    }

    func windowWillClose(_ notification: Notification) {
        // The window is still marked visible while this delegate method runs.
        DispatchQueue.main.async { [weak self] in self?.updateActivationPolicy() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings(initialTab: 0)
        return true
    }

    private func showPromptChannelFailure(_ message: String) {
        if let lastPromptFailure, lastPromptFailure.message == message,
           Date().timeIntervalSince(lastPromptFailure.date) < 10 { return }
        lastPromptFailure = (message, Date())
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = AppLanguage.localized("Route request unavailable")
        alert.informativeText = message
        alert.addButton(withTitle: AppLanguage.localized("OK"))
        alert.runModal()
        updateActivationPolicy()
    }

    private func startPromptFailureLogMonitoring() {
        let logURL = URL(fileURLWithPath: "/Library/Logs/ipFeat/network.log")
        promptFailureLogOffset = (try? logURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            .map(UInt64.init) ?? 0
        promptFailureLogTimer?.invalidate()
        promptFailureLogTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkPromptFailureLog() }
        }
    }

    private func checkPromptFailureLog() {
        let logURL = URL(fileURLWithPath: "/Library/Logs/ipFeat/network.log")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let fileSize = (attributes[.size] as? NSNumber)?.uint64Value else { return }
        if fileSize < promptFailureLogOffset { promptFailureLogOffset = 0 }
        guard fileSize > promptFailureLogOffset,
              let handle = try? FileHandle(forReadingFrom: logURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: promptFailureLogOffset)
            let data = try handle.read(upToCount: Int(min(fileSize - promptFailureLogOffset, 64 * 1024))) ?? Data()
            promptFailureLogOffset += UInt64(data.count)
            guard let text = String(data: data, encoding: .utf8) else { return }
            let markers = ["ipFeat prompt unavailable:", "process DNS packet", "connection: open connection",
                           "connection: listen packet connection", "is not supported by outbound"]
            for line in text.split(whereSeparator: \.isNewline).reversed() where line.contains("ERROR") {
                if let marker = markers.compactMap({ line.range(of: $0) }).first {
                    routingStore.reportNetworkDiagnostic(String(line[marker.lowerBound...]))
                    break
                }
            }
        } catch {
            promptFailureLogOffset = fileSize
        }
    }
}
