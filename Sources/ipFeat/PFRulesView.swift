import AppKit
import SwiftUI

struct PFRulesView: View {
    private enum Source: String, CaseIterable {
        case kernel = "В ядре macOS"
        case disk = "На диске"
    }

    @Environment(\.dismiss) private var dismiss
    @State private var source = Source.kernel
    @State private var loadedRules: String?
    @State private var diskRules = ""
    @State private var error: String?
    @State private var reading = false
    @State private var readAt: Date?

    private var displayedRules: String {
        source == .kernel ? (loadedRules ?? "") : diskRules
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Правила PF").font(.headline)
                Spacer()
                Button("Скопировать") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayedRules, forType: .string)
                }.disabled(displayedRules.isEmpty)
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            Picker("Источник", selection: $source) {
                ForEach(Source.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)

            switch source {
            case .kernel:
                HStack {
                    Button("Прочитать из ядра") { Task { await readKernel() } }
                        .disabled(reading)
                    if reading {
                        ProgressView().controlSize(.small)
                    } else if let readAt {
                        Text(readAt, style: .time).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("Показывает состояние PF, основные правила и счётчики правил ipFeat. macOS запрашивает права администратора.")
                    .font(.caption).foregroundStyle(.secondary)
                if let error {
                    Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
            case .disk:
                Button("Перечитать файлы") { Task { await readDisk() } }
                Text("Файлы показывают установленную конфигурацию PF.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: displayedRules)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(.quaternary.opacity(0.25))
        }
        .padding()
        .frame(minWidth: 780, minHeight: 470)
        .task { await readDisk() }
    }

    private func readKernel() async {
        guard !reading else { return }
        reading = true
        defer { reading = false }
        error = nil
        let result = await NetworkServiceManager.readLoadedPFRules()
        if result.success {
            loadedRules = result.output
            readAt = Date()
        } else {
            loadedRules = nil
            readAt = nil
            error = result.output.isEmpty ? "Не удалось прочитать загруженные правила PF." : result.output
        }
    }

    private func readDisk() async {
        diskRules = await Task.detached(priority: .utility) {
            let paths = ["/etc/pf.anchors/com.ipfeat", "/etc/pf.anchors/com.ipinformer"]
            return paths.map { path in
                let content: String
                do {
                    content = try String(contentsOfFile: path, encoding: .utf8)
                } catch {
                    content = error.localizedDescription
                }
                return "\(path)\n\(content)"
            }.joined(separator: "\n\n")
        }.value
    }
}
