import SwiftUI

enum RoutingPriorityDestination: Hashable {
    case profiles, redirects, domains, ipRoutes, applications, defaultRoute
}

struct RoutingPrioritySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var order: [RoutingPriorityLayer]
    @State private var dropTarget: RoutingPriorityLayer?
    @State private var errorMessage: String?
    private let originalOrder: [RoutingPriorityLayer]
    let defaultRoute: String
    let showsWebKit: Bool
    let save: ([RoutingPriorityLayer]) throws -> Void
    let open: (RoutingPriorityDestination) -> Void

    init(order: [RoutingPriorityLayer], defaultRoute: String, showsWebKit: Bool,
         save: @escaping ([RoutingPriorityLayer]) throws -> Void,
         open: @escaping (RoutingPriorityDestination) -> Void) {
        let normalized = RoutingPriorityLayer.normalized(order)
        originalOrder = normalized
        _order = State(initialValue: normalized)
        self.defaultRoute = defaultRoute
        self.showsWebKit = showsWebKit
        self.save = save
        self.open = open
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Routing priorities").font(.headline)
            Text("Rules are checked from top to bottom. Drag rows by the handle to change their priority.")
                .font(.caption).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                fixedRow("No network", destination: .profiles)
                fixedRow("Local redirects", destination: .redirects)
                fixedRow("Domain routes", destination: .domains)
                ForEach(order) { layer in
                    movableRow(layer)
                }
                if showsWebKit {
                    fixedRow("WebKit route", destination: .defaultRoute)
                }
                fixedRow("Маршрут по умолчанию", destination: .defaultRoute, detail: defaultRoute)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.quaternary)
                    .allowsHitTesting(false)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Reset order") { order = RoutingPriorityLayer.allCases }
                    .disabled(order == RoutingPriorityLayer.allCases)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Apply") {
                    do {
                        try save(order)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(order == originalOrder)
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    private func fixedRow(_ title: LocalizedStringKey, destination: RoutingPriorityDestination,
                          detail: String? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "lock").foregroundStyle(.secondary).frame(width: 26)
                .accessibilityLabel(Text("Fixed priority"))
            Text(title)
            Spacer()
            if let detail { Text(detail).foregroundStyle(.secondary).lineLimit(1) }
            openButton(destination, title: title)
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(Color.secondary.opacity(0.08))
    }

    private func movableRow(_ layer: RoutingPriorityLayer) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .fontWeight(.semibold)
                .foregroundStyle(Color.accentColor)
                .frame(width: 26, height: 24)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .draggable(layer.rawValue)
                .accessibilityHidden(true)
            Text(layer.title)
            Spacer()
            openButton(layer.destination, title: layer.title)
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(dropTarget == layer ? Color.accentColor.opacity(0.20) : Color(nsColor: .controlBackgroundColor))
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { items, _ in
            guard let rawValue = items.first, let source = RoutingPriorityLayer(rawValue: rawValue),
                  let index = order.firstIndex(of: layer) else { return false }
            return move(source, to: index)
        } isTargeted: { targeted in
            if targeted { dropTarget = layer }
            else if dropTarget == layer { dropTarget = nil }
        }
        .contextMenu {
            if let index = order.firstIndex(of: layer) {
                Button("Move up") { _ = move(layer, to: index - 1) }.disabled(index == order.startIndex)
                Button("Move down") { _ = move(layer, to: index + 1) }.disabled(index == order.count - 1)
            }
        }
    }

    private func openButton(_ destination: RoutingPriorityDestination, title: LocalizedStringKey) -> some View {
        Button {
            open(destination)
        } label: {
            Image(systemName: "arrow.right")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(title))
        .disabled(order != originalOrder)
    }

    @discardableResult
    private func move(_ layer: RoutingPriorityLayer, to index: Int) -> Bool {
        guard let source = order.firstIndex(of: layer), order.indices.contains(index), source != index else {
            return false
        }
        withAnimation {
            order.remove(at: source)
            order.insert(layer, at: index)
        }
        errorMessage = nil
        return true
    }
}

private extension RoutingPriorityLayer {
    var title: LocalizedStringKey {
        switch self {
        case .personalIP: "Personal IP profiles"
        case .commands: "Child commands and saved processes"
        case .personalApplication: "Personal application profiles"
        case .ipGroup: "IP group profiles"
        case .applicationGroup: "Application group profiles"
        }
    }

    var destination: RoutingPriorityDestination {
        switch self {
        case .personalIP, .ipGroup: .ipRoutes
        case .commands, .personalApplication, .applicationGroup: .applications
        }
    }
}
