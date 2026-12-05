import AppKit
import Darwin
import SwiftUI

@MainActor
final class NetworkDiagnosticsWindow: NSObject, ObservableObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(store: RoutingStore, service: NetworkServiceManager) {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = "Диагностика сети ipFeat"
            window.minSize = NSSize(width: 740, height: 500)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentViewController = NSHostingController(
                rootView: NetworkDiagnosticsView(store: store, service: service)
                    .environment(\.locale, AppLanguage.locale)
            )
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

enum NetworkLogCategory: String, CaseIterable {
    case all = "Все события"
    case error = "Ошибки"
    case service = "Служба и TUN"
    case routing = "Правила и маршруты"
    case sockets = "Сокеты"
    case dns = "DNS"
    case prompts = "Запросы доступа"

    func matches(_ text: String) -> Bool {
        switch self {
        case .all: return true
        case .error: return text.contains("ERROR") || text.contains("FATAL")
        case .service: return text.contains("ipFeatNetwork:") || text.contains("started at ")
            || text.contains("sing-box started") || text.contains("default interface ")
        case .routing: return text.contains("match[") || text.contains("ipFeat route:")
            || text.contains("outbound/") || text.contains("found process path:")
        case .sockets: return text.contains("ipfeat-socket:") || text.contains("outbound interface ")
        case .dns: return text.localizedCaseInsensitiveContains("dns")
        case .prompts: return text.localizedCaseInsensitiveContains("ipFeat prompt")
        }
    }
}

struct NetworkLogEntry: Identifiable, Sendable {
    let id: UInt64
    let text: String
    let connectionID: String?
    let rawByteCount: Int

    private static let color = try! NSRegularExpression(pattern: "\\u001B\\[[0-9;]*m")
    private static let connection = try! NSRegularExpression(pattern: #"\[([0-9]+) [^\]]+\]"#)

    init(offset: UInt64, bytes: Data.SubSequence) {
        id = offset
        rawByteCount = bytes.count + 1
        let raw = String(decoding: bytes, as: UTF8.self)
        text = Self.color.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
        if let match = Self.connection.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range(at: 1), in: text) {
            connectionID = String(text[range])
        } else {
            connectionID = nil
        }
    }
}

enum NetworkLogReader {
    struct Position: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let start: UInt64
        let end: UInt64
    }

    struct Page: Sendable {
        let position: Position
        let entries: [NetworkLogEntry]
        let reset: Bool
    }

    enum Direction: Sendable { case latest, oldest, earlier, newer }
    static let url = URL(fileURLWithPath: "/Library/Logs/ipFeat/network.log")
    static let pageBytes: UInt64 = 192 * 1024

    static func read(url: URL = Self.url, previous: Position?, direction: Direction) throws -> Page {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let device = UInt64(UInt32(bitPattern: info.st_dev))
        let inode = UInt64(info.st_ino)
        let length = UInt64(info.st_size)
        let valid = previous.map { $0.device == device && $0.inode == inode && $0.end <= length } ?? false
        let request: Direction = valid || direction == .oldest ? direction : .latest
        let limit = request == .earlier ? (previous?.start ?? length) : length
        let from: UInt64
        switch request {
        case .oldest: from = 0
        case .newer: from = previous?.end ?? 0
        case .earlier, .latest: from = limit - min(pageBytes, limit)
        }
        let to = request == .newer || request == .oldest ? min(limit, from + pageBytes) : limit

        // A backward read can start in the middle of a line. The next older
        // page ends at the start of the first complete line we returned.
        var discardPrefix = request != .newer && from > 0
        if discardPrefix {
            try handle.seek(toOffset: from - 1)
            discardPrefix = try handle.read(upToCount: 1)?.first != 10
        }
        try handle.seek(toOffset: from)
        let data = try handle.read(upToCount: Int(to - from)) ?? Data()
        let cut = discardPrefix ? data.firstIndex(of: 10).map { $0 + 1 } ?? data.endIndex : data.startIndex
        let end = data[cut...].lastIndex(of: 10).map { $0 + 1 } ?? cut
        let startOffset = from + UInt64(cut)
        let endOffset = from + UInt64(end)
        var entries: [NetworkLogEntry] = []
        var lineOffset = startOffset
        for line in data[cut..<end].split(separator: 10, omittingEmptySubsequences: false) {
            if !line.isEmpty {
                entries.append(NetworkLogEntry(offset: lineOffset, bytes: line))
            }
            lineOffset += UInt64(line.count + 1)
        }
        // Very long partial lines must not trap the reader at the same byte.
        let position = Position(device: device, inode: inode,
                                start: discardPrefix && cut == data.endIndex ? from : startOffset,
                                end: request == .newer && end == data.startIndex && to < length ? to : endOffset)
        return Page(position: position, entries: entries, reset: !valid || request == .latest || request == .oldest)
    }
}

@MainActor
private final class NetworkDiagnosticsLog: ObservableObject {
    @Published private(set) var entries: [NetworkLogEntry] = []
    @Published private(set) var hasEarlier = false
    @Published private(set) var message: String?
    private var position: NetworkLogReader.Position?
    private var reading = false
    private let maximumRows = 12_000

    func read(_ direction: NetworkLogReader.Direction) async {
        guard !reading else { return }
        reading = true
        defer { reading = false }
        let previous = position
        do {
            let page = try await Task.detached(priority: .utility) {
                try NetworkLogReader.read(previous: previous, direction: direction)
            }.value
            let loaded: [NetworkLogEntry]
            if page.reset {
                loaded = page.entries
            } else if direction == .earlier {
                loaded = Array((page.entries + entries).prefix(maximumRows))
            } else {
                loaded = Array((entries + page.entries).suffix(maximumRows))
            }
            position = NetworkLogReader.Position(
                device: page.position.device, inode: page.position.inode,
                start: direction == .newer && !page.reset ? (loaded.first?.id ?? previous?.start ?? page.position.start) : page.position.start,
                end: direction == .earlier && !page.reset
                    ? ((loaded.count == maximumRows ? loaded.last.map { $0.id + UInt64($0.rawByteCount) } : nil)
                        ?? previous?.end ?? page.position.end)
                    : page.position.end
            )
            if loaded.first?.id != entries.first?.id || loaded.last?.id != entries.last?.id || page.reset {
                entries = loaded
            }
            hasEarlier = (position?.start ?? 0) > 0
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }
}

struct NetworkDiagnosticsView: View {
    @ObservedObject var store: RoutingStore
    @ObservedObject var service: NetworkServiceManager
    @StateObject private var log = NetworkDiagnosticsLog()
    @State private var filter = NetworkLogCategory.all
    @State private var search = ""
    @State private var paused = false
    @State private var selected: Set<UInt64> = []
    @State private var detail: NetworkLogEntry?
    @State private var copyStatus: String?

    private var visible: [NetworkLogEntry] {
        log.entries.filter { filter.matches($0.text) && (search.isEmpty || $0.text.localizedCaseInsensitiveContains(search)) }
    }

    var body: some View {
        let rows = visible
        let selectedRows = rows.filter { selected.contains($0.id) }
        VStack(alignment: .leading, spacing: 10) {
            status
            HStack {
                TextField("Поиск по загруженным строкам", text: $search)
                Picker("События", selection: $filter) {
                    ForEach(NetworkLogCategory.allCases, id: \.self) { category in
                        Text(category.rawValue).tag(category)
                    }
                }
                .fixedSize()
                Toggle("Пауза", isOn: $paused).toggleStyle(.checkbox)
            }
            HStack {
                Button("Начало журнала") {
                    paused = true
                    selected.removeAll()
                    Task { await log.read(.oldest) }
                }
                Button("Ранние записи") {
                    paused = true
                    Task { await log.read(.earlier) }
                }.disabled(!log.hasEarlier)
                Button("Последние записи") {
                    paused = false
                    Task { await log.read(.latest) }
                }
                Spacer()
                Button("История соединения") {
                    detail = selectedRows.first
                }.disabled(selectedRows.isEmpty)
                Button("Копировать выделенное") {
                    copy(selectedRows.map(\.text))
                }.disabled(selectedRows.isEmpty)
                Button("Копировать все строки") {
                    copy(rows.map(\.text))
                }
                .help("Копирует все загруженные строки текущего фильтра, включая строки за пределами экрана.")
                .disabled(rows.isEmpty)
            }
            if let copyStatus {
                Text(copyStatus).font(.caption).foregroundStyle(.secondary)
            }
            if let message = log.message {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ScrollViewReader { scroll in
                List(selection: $selected) {
                    ForEach(rows) { entry in
                        Text(entry.text)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(2)
                            .tag(entry.id)
                            .help(entry.text)
                    }
                }
                .contextMenu(forSelectionType: UInt64.self) { ids in
                    let menuRows = rows.filter { ids.contains($0.id) }
                    if let first = menuRows.first {
                        Button("История соединения") { detail = first }
                        Button("Копировать выделенное") { copy(menuRows.map(\.text)) }
                    }
                }
                .onCopyCommand {
                    guard !selectedRows.isEmpty else { return [] }
                    let text = selectedRows.map(\.text).joined(separator: "\n")
                    return [NSItemProvider(object: text as NSString)]
                }
                .onChange(of: rows.last?.id) { id in
                    if !paused, search.isEmpty, selected.isEmpty, let id {
                        scroll.scrollTo(id, anchor: .bottom)
                    }
                }
            }
            .overlay {
                if rows.isEmpty && log.message == nil {
                    Text("Нет записей для выбранного фильтра").foregroundStyle(.secondary)
                }
            }
            Toggle("Подробные записи о маршрутах и сокетах", isOn: Binding(
                get: { store.configuration.detailedNetworkLog },
                set: { store.setDetailedNetworkLog($0) }
            )).toggleStyle(.checkbox)
            if store.validationMessage.hasPrefix("Не применено:") {
                Text(store.validationMessage).font(.caption).foregroundStyle(.orange)
            }
            Text("Изменение подробности перезапускает движок. Журнал сокетов показывает привязку интерфейса. Решение PF для отдельного пакета в этом журнале не записывается.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .task {
            await log.read(.latest)
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                if !paused { await log.read(.newer) }
            }
        }
        .task {
            while !Task.isCancelled {
                await service.refresh()
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            }
        }
        .sheet(item: $detail) { entry in
            let lines = entry.connectionID.map { id in log.entries.filter { $0.connectionID == id }.map(\.text) }
                ?? [entry.text]
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(entry.connectionID.map { "Соединение \($0)" } ?? "Запись журнала").font(.headline)
                    Spacer()
                    Button("Копировать") { copy(lines) }
                    Button("Закрыть") { detail = nil }
                }
                ScrollView {
                    Text(lines.joined(separator: "\n")).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding().frame(width: 840, height: 440)
        }
    }

    private var status: some View {
        let state = service.snapshot
        let runningVersion = state.managedEnginePID == nil ? nil : LocalSingBoxPatch.activeRevision
        let observedInterface = log.entries.reversed().lazy.compactMap { entry in
            entry.text.range(of: "updated default interface ").map { range in
                String(entry.text[range.upperBound...].prefix { $0 != "," && !$0.isWhitespace })
            }
        }.first
        return HStack(spacing: 14) {
            Label(state.networkHealthy ? "Служба работает" : "Служба не готова",
                  systemImage: state.networkHealthy ? "checkmark.circle" : "exclamationmark.circle")
            if let runningVersion { Text("Патч \(runningVersion)") }
            if let pid = state.managedEnginePID { Text("PID \(pid)") }
            if let tunnel = state.tunnelInterface { Text("TUN \(tunnel)") }
            if let observedInterface { Text("Интерфейс в журнале \(observedInterface)") }
        }
        .font(.caption)
    }

    private func copy(_ lines: [String]) {
        NSPasteboard.general.clearContents()
        let written = NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        copyStatus = written ? "Скопировано строк: \(lines.count)" : "Не удалось записать текст в буфер обмена"
    }
}
