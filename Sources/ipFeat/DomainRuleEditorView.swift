import SwiftUI

struct DomainRuleEditorView: View {
    let availableTags: [String]
    let routeNames: [String: String]
    let onSave: (DomainRouteRule) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: DomainRouteRule
    @State private var errorMessage = ""

    init(rule: DomainRouteRule, availableTags: [String], routeNames: [String: String],
         onSave: @escaping (DomainRouteRule) throws -> Void) {
        self.availableTags = availableTags
        self.routeNames = routeNames
        self.onSave = onSave
        _draft = State(initialValue: rule)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Domain route").font(.title2.weight(.semibold))
            TextField("*.example.com", text: $draft.pattern)
                .textFieldStyle(.roundedBorder)
            Text("Use an exact name such as example.com or a subdomain mask such as *.example.com. The mask does not include example.com itself.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Route", selection: $draft.outboundTag) {
                ForEach(availableTags, id: \.self) { tag in
                    Text(routeNames[tag] ?? tag).tag(tag)
                }
            }
            Toggle("Enabled", isOn: $draft.enabled)
            if !errorMessage.isEmpty { Text(errorMessage).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    do {
                        draft.pattern = draft.normalizedPattern
                        try onSave(draft)
                        dismiss()
                    } catch { errorMessage = error.localizedDescription }
                }.buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

struct IPRouteEditorView: View {
    let groups: [RoutingGroup]
    let profiles: [RoutingProfile]
    let onSave: (SavedIPRoute) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SavedIPRoute
    @State private var errorMessage: String?

    init(route: SavedIPRoute, groups: [RoutingGroup], profiles: [RoutingProfile],
         onSave: @escaping (SavedIPRoute) throws -> Void) {
        self.groups = groups
        self.profiles = profiles
        self.onSave = onSave
        _draft = State(initialValue: route)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("IP route").font(.title2.weight(.semibold))
            TextField("IPv4 address", text: $draft.address, prompt: Text("192.0.2.1"))
                .textFieldStyle(.roundedBorder)
            Picker("Category", selection: $draft.groupID) {
                ForEach(groups) { group in
                    Text(group.displayName).tag(group.id)
                }
            }
            Picker("Личный профиль", selection: $draft.profileID) {
                Text("Group or default route").tag(UUID?.none)
                ForEach(profiles) { profile in
                    Text(profile.displayName).tag(Optional(profile.id))
                }
            }
            Toggle("Enabled", isOn: $draft.enabled)
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    do {
                        try onSave(draft)
                        dismiss()
                    } catch { errorMessage = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
