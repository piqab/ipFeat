import AppKit
import SwiftUI

@MainActor
private enum RoutingIconCache {
    static let icons = NSCache<NSString, NSImage>()

    static func icon(for path: String) -> NSImage {
        if let cached = icons.object(forKey: path as NSString) { return cached }
        let loaded = NSWorkspace.shared.icon(forFile: path)
        icons.setObject(loaded, forKey: path as NSString)
        return loaded
    }
}

enum RoutingSettingsSection { case programs, profiles }

private enum GroupEntry: Identifiable {
    case application(RoutedApplication)
    case process(SavedProcessRoute)

    var id: UUID {
        switch self {
        case .application(let value): value.id
        case .process(let value): value.id
        }
    }

    var name: String {
        switch self {
        case .application(let value): value.name
        case .process(let value): URL(fileURLWithPath: value.executablePath).lastPathComponent
        }
    }
}

struct RoutingSettingsView: View {
    @ObservedObject var store: RoutingStore
    let section: RoutingSettingsSection
    var openProfiles: () -> Void = {}
    @State private var addError: String?
    @State private var processRouteError: String?
    @State private var expandedGroupIDs: Set<UUID> = []
    @State private var isUngroupedExpanded = false
    @State private var isRedirectsExpanded = false
    @State private var isDomainsExpanded = false
    @State private var domainSearch = ""
    @State private var isIPRoutesExpanded = false
    @State private var ipRouteSearch = ""
    @State private var editingIPRoute: SavedIPRoute?
    @State private var ipRouteError: String?
    @State private var programSearch = ""
    @State private var editingDomainRule: DomainRouteRule?
    @State private var editingGroupID: UUID?
    @State private var selectedApplicationIDs: Set<UUID> = []
    @State private var selectedProcessRouteIDs: Set<UUID> = []
    @ObservedObject private var traffic = TrafficStatistics.shared
    @State private var applicationTraffic: [UUID: TrafficBytes] = [:]
    @State private var trafficCalculationGeneration = 0
    @State private var isProgramsVisible = false
    @State private var trafficResetApplication: RoutedApplication?
    @State private var trafficResetError: String?
    @State private var showsRoutingPriorities = false
    @State private var priorityDestination: RoutingPriorityDestination?
    private let trafficTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch section {
                    case .programs:
                        defaultRouteSection.id(RoutingPriorityDestination.defaultRoute)
                        Divider()
                        Button("Routing priorities", systemImage: "list.bullet") {
                            showsRoutingPriorities = true
                        }
                        domainsSection.id(RoutingPriorityDestination.domains)
                        Divider()
                        ipRoutesSection.id(RoutingPriorityDestination.ipRoutes)
                        Divider()
                        applicationsSection.id(RoutingPriorityDestination.applications)
                        Divider()
                        redirectsSection.id(RoutingPriorityDestination.redirects)
                    case .profiles:
                        profilesSection
                    }
                }
                .padding(20)
            }
            .sheet(isPresented: $showsRoutingPriorities, onDismiss: {
                guard let destination = priorityDestination else { return }
                priorityDestination = nil
                switch destination {
                case .profiles: openProfiles()
                case .domains: isDomainsExpanded = true
                case .ipRoutes: isIPRoutesExpanded = true
                case .redirects: isRedirectsExpanded = true
                case .applications, .defaultRoute: break
                }
                withAnimation { scroll.scrollTo(destination, anchor: .top) }
            }) {
                RoutingPrioritySheet(
                    order: store.configuration.routingPriorityOrder,
                    defaultRoute: defaultRouteTitle,
                    showsWebKit: store.selectedWebKitProfileID != nil,
                    save: store.applyRoutingPriorityOrder
                ) { destination in
                    priorityDestination = destination
                    showsRoutingPriorities = false
                }
            }
        }
        .sheet(item: $editingDomainRule) { rule in
            DomainRuleEditorView(rule: rule, availableTags: store.outboundTags,
                                 routeNames: Dictionary(uniqueKeysWithValues: store.outboundTags.map {
                                     ($0, store.configuration.outboundDisplayName(for: $0))
                                 })) { updated in
                try store.saveDomainRule(updated)
            }
        }
        .sheet(item: $editingIPRoute) { route in
            IPRouteEditorView(route: route, groups: store.configuration.groups, profiles: store.configuration.profiles) {
                try store.saveSavedIPRoute($0)
                ipRouteError = nil
            }
        }
        .onAppear {
            if case .programs = section {
                isProgramsVisible = true
                traffic.refreshInBackground(applications: store.configuration.applications)
                refreshApplicationTraffic()
            }
        }
        .onDisappear { isProgramsVisible = false }
        .onReceive(trafficTimer) { _ in
            if isProgramsVisible { traffic.refreshInBackground(applications: store.configuration.applications) }
        }
        .onChange(of: traffic.live?.updatedAt) { _ in
            if isProgramsVisible { refreshApplicationTraffic() }
        }
        .onChange(of: store.configuration.applications) { _ in
            if isProgramsVisible { refreshApplicationTraffic() }
        }
        .confirmationDialog("Reset traffic counter?", isPresented: Binding(
            get: { trafficResetApplication != nil },
            set: { if !$0 { trafficResetApplication = nil } }
        ), titleVisibility: .visible) {
            Button("Reset counter", role: .destructive) {
                if let application = trafficResetApplication {
                    do {
                        traffic.refresh(applications: store.configuration.applications)
                        try traffic.resetApplication(application, applications: store.configuration.applications)
                        refreshApplicationTraffic()
                        trafficResetError = nil
                    } catch { trafficResetError = error.localizedDescription }
                }
                trafficResetApplication = nil
            }
        } message: {
            Text(trafficResetApplication?.name ?? "")
        }
    }

    private var domainsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                categoryDisclosureButton(isExpanded: $isDomainsExpanded, title: "Domain routes")
                Text("Domain routes").font(.headline)
                Spacer()
                Button("Add domain rule", systemImage: "plus") {
                    editingDomainRule = DomainRouteRule(pattern: "", outboundTag:
                        store.outboundTags.contains("direct") ? "direct" : (store.outboundTags.first ?? ""))
                    isDomainsExpanded = true
                }.disabled(store.outboundTags.isEmpty)
            }
            if isDomainsExpanded {
                TextField("Search domains", text: $domainSearch)
                    .textFieldStyle(.roundedBorder)
                let visible = store.configuration.domainRules
                    .filter { domainSearch.isEmpty || $0.pattern.localizedCaseInsensitiveContains(domainSearch) }
                    .sorted { $0.normalizedPattern < $1.normalizedPattern }
                if visible.isEmpty {
                    Text("For example: *.com → direct, *.blabla.eu → proxy")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(visible) { rule in
                    HStack {
                        Toggle("", isOn: Binding(
                            get: { store.configuration.domainRules.first(where: { $0.id == rule.id })?.enabled ?? false },
                            set: { store.setDomainRuleEnabled(rule.id, enabled: $0) }
                        )).labelsHidden()
                        Text(rule.pattern).font(.system(.body, design: .monospaced))
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text(store.configuration.outboundDisplayName(for: rule.outboundTag))
                        Spacer()
                        Button("Edit") { editingDomainRule = rule }
                        Button(role: .destructive) { store.removeDomainRule(rule.id) } label: {
                            Image(systemName: "trash")
                        }.buttonStyle(.borderless)
                    }
                }
                Text("Rules apply to every program before its normal route. A blocked program stays blocked. More specific domains win. Patch 1.14.4-17 can optionally prompt for every intercepted connection. Only IPv4 connections are routed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var ipRoutesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                categoryDisclosureButton(isExpanded: $isIPRoutesExpanded, title: "IP routes")
                Text("IP routes").font(.headline)
                Spacer()
                Button("Add IP route", systemImage: "plus") {
                    editingIPRoute = SavedIPRoute(address: "")
                    isIPRoutesExpanded = true
                }
            }
            if isIPRoutesExpanded {
                TextField("Search IP addresses", text: $ipRouteSearch)
                    .textFieldStyle(.roundedBorder)
                if let ipRouteError {
                    Text(ipRouteError).font(.caption).foregroundStyle(.red)
                }
                let visible = store.configuration.savedIPRoutes
                    .filter { ipRouteSearch.isEmpty || $0.address.contains(ipRouteSearch) }
                    .sorted { $0.address.localizedStandardCompare($1.address) == .orderedAscending }
                if visible.isEmpty {
                    Text(LocalizedStringKey(ipRouteSearch.isEmpty ? "No saved IP routes" : "No matching IP addresses"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(visible) { route in
                    savedIPRow(route)
                }
            }
        }
    }

    private func savedIPRow(_ route: SavedIPRoute) -> some View {
        let configuration = store.configuration
        let profileID = configuration.effectiveProfileID(groupID: route.groupID, profileID: route.profileID)
        let profile = configuration.profiles.first { $0.id == profileID }
        let group = configuration.groups.first { $0.id == route.groupID }
        return HStack {
            Toggle("Enable route", isOn: Binding(
                get: { store.configuration.savedIPRoutes.first(where: { $0.id == route.id })?.enabled ?? false },
                set: { enabled in
                    do {
                        try store.setSavedIPRouteEnabled(route.id, enabled: enabled)
                        ipRouteError = nil
                    } catch { ipRouteError = error.localizedDescription }
                }
            )).labelsHidden()
            Text(route.address).font(.body.monospaced()).textSelection(.enabled)
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            Text(profile?.displayName ?? defaultRouteTitle)
            if let group {
                Text(group.displayName).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Edit") { editingIPRoute = route }
            Button("Delete", systemImage: "trash", role: .destructive) {
                store.removeSavedIPRoute(route.id)
                ipRouteError = nil
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
    }

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Профили").font(.headline)
                Spacer()
                Button("Добавить профиль", systemImage: "plus") { store.addProfile() }
            }

            if store.configuration.profiles.isEmpty {
                emptyHint("Создайте профиль и выберите outbound из основной конфигурации.")
            }

            ForEach(store.configuration.profiles) { profile in
                profileEditor(profile)
            }
        }
    }

    private var defaultRouteSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Маршрут остальных программ").font(.headline)
            Picker("Маршрут по умолчанию", selection: Binding(
                get: { store.selectedDefaultRoute },
                set: { store.setDefaultRoute($0) }
            )) {
                if case .outbound(let selectedTag) = store.selectedDefaultRoute,
                   !store.outboundTags.contains(selectedTag) {
                    Text("\(selectedTag) · не найден").tag(DefaultRoute.outbound(selectedTag))
                }
                ForEach(store.outboundTags, id: \.self) { tag in
                    Text(store.configuration.outboundDisplayName(for: tag)).tag(DefaultRoute.outbound(tag))
                }
                Text("Только этот Mac").tag(DefaultRoute.localOnly)
                Text("Без сети").tag(DefaultRoute.block)
            }
            .frame(maxWidth: 420)
            Text("Действует для программ без личного или группового профиля, включая выключенные. Общие правила импортированного JSON для них не применяются. В вариантах «Только этот Mac» и «Без сети» localhost остаётся доступен.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("WebKit route", selection: Binding(
                get: { store.selectedWebKitProfileID },
                set: { store.setWebKitProfile($0) }
            )) {
                Text("Follow normal rules").tag(UUID?.none)
                if let selected = store.configuration.webKitProfileID,
                   !store.configuration.profiles.contains(where: { $0.id == selected }) {
                    Text("Missing profile").tag(Optional(selected))
                }
                ForEach(store.configuration.profiles) { profile in
                    Text(profile.displayName).tag(Optional(profile.id))
                }
            }
            .frame(maxWidth: 420)
            Text("The WebKit networking process can serve pages from multiple apps. This profile applies to all of them when no more specific process rule matches. New connections use the changed route; an unpatched engine may restart.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func profileEditor(_ profile: RoutingProfile) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                if profile.isBuiltIn {
                    Text(AppLanguage.localized(builtInDescription(profile.kind)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                  HStack {
                    Text("Маршрут sing-box")
                    Picker("", selection: profileBinding(profile, \.outboundTag)) {
                        if !store.outboundTags.contains(profile.outboundTag), !profile.outboundTag.isEmpty {
                            Text("\(profile.outboundTag) · не найден").tag(profile.outboundTag)
                        }
                        Text("Не выбран").tag("")
                        ForEach(store.outboundTags, id: \.self) { tag in
                            Text(tag).tag(tag)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 330)
                    Spacer()
                  }
                }
                Text("Параметры сервера, физического интерфейса и цепочки прокси задаются внутри выбранного outbound.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 6)
        } label: {
            HStack {
                if profile.isBuiltIn {
                    Text(profile.displayName)
                } else {
                    TextField("Название профиля", text: profileBinding(profile, \.name))
                        .textFieldStyle(.plain)
                }
                Spacer()
                Text(profile.isBuiltIn ? AppLanguage.localized("встроенный") :
                     (profile.outboundTag.isEmpty ? AppLanguage.localized("outbound не выбран") : profile.outboundTag))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if !profile.isBuiltIn {
                    Button(role: .destructive) { store.removeProfile(profile) } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var redirectsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                categoryDisclosureButton(isExpanded: $isRedirectsExpanded, title: "Local redirects")
                Text("Перенаправления во внутреннюю сеть").font(.headline)
                Spacer()
                Button("Добавить правило", systemImage: "plus") {
                    store.addRedirect()
                    isRedirectsExpanded = true
                }
                    .disabled(store.configuration.applications.isEmpty)
            }
            if isRedirectsExpanded {
            if store.configuration.redirects.isEmpty {
                emptyHint("Например: Blisk · example.com:443 → 192.168.101.200:32445")
            }
            ForEach(store.configuration.redirects) { redirect in
                HStack(spacing: 7) {
                    Toggle("", isOn: redirectBinding(redirect, \.enabled)).labelsHidden()
                    Picker("", selection: redirectBinding(redirect, \.applicationID)) {
                        Text("Программа").tag(UUID?.none)
                        ForEach(store.configuration.applications) { app in
                            Text(app.name).tag(Optional(app.id))
                        }
                    }.frame(width: 145)
                    TextField("example.com", text: redirectBinding(redirect, \.sourceDomain)).frame(minWidth: 130)
                    Text(":")
                    TextField("443", value: redirectBinding(redirect, \.sourcePort), format: .number).frame(width: 52)
                    Image(systemName: "arrow.right")
                    TextField("127.0.0.1", text: redirectBinding(redirect, \.targetAddress)).frame(width: 125)
                    Text(":")
                    TextField("443", value: redirectBinding(redirect, \.targetPort), format: .number).frame(width: 60)
                    Button(role: .destructive) { store.removeRedirect(redirect) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                }
                .controlSize(.small)
            }
            Text("TCP перенаправляется напрямую; UDP/QUIC для совпавшего домена и порта блокируется. Сертификат внутреннего сервиса должен соответствовать исходному домену.")
                .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func builtInDescription(_ kind: RoutingProfileKind) -> String {
        switch kind {
        case .block: return "Полностью блокирует сетевой трафик выбранной программы."
        case .localOnly: return "Разрешает только localhost (127.0.0.0/8 и ::1), остальное блокирует."
        case .localNetwork: return "Разрешает localhost, частные подсети и Bonjour/mDNS; публичные адреса блокирует."
        case .outbound: return ""
        }
    }

    private var applicationsSection: some View {
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Search apps, groups and saved processes", text: $programSearch)
                .textFieldStyle(.roundedBorder)
            HStack {
                Text("Программы и группы").font(.headline)
                Spacer()
                Button("Добавить группу", systemImage: "folder.badge.plus") { store.addGroup() }
            }
            Text("Добавление, удаление и перенос программ меняют правила sing-box. При их применении текущие соединения могут прерваться; выбор нескольких программ за один раз вызывает одно обновление.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !store.applicationActionMessage.isEmpty {
                Text(store.applicationActionMessage).font(.caption).foregroundStyle(.secondary)
            }

            if let addError {
                Text(addError).font(.caption).foregroundStyle(.red)
            }
            if let processRouteError {
                Text(processRouteError).font(.caption).foregroundStyle(.red)
            }
            if let message = trafficResetError ?? traffic.error {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            ForEach(store.configuration.groups.filter { group in
                programSearch.isEmpty || group.displayName.localizedCaseInsensitiveContains(programSearch)
                    || store.configuration.applications.contains { $0.groupID == group.id && applicationMatchesSearch($0, query: programSearch) }
                    || store.configuration.savedProcessRoutes.contains {
                        $0.groupID == group.id && matchesSearch(processName($0), path: $0.executablePath, query: programSearch)
                    }
            }) { group in
                groupCard(group, applicationTraffic: applicationTraffic)
            }

            if programSearch.isEmpty || !filteredUngroupedApplications.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    categoryDisclosureButton(isExpanded: $isUngroupedExpanded, title: "Without group")
                    Label("Без группы", systemImage: "square.stack")
                        .font(.headline)
                    Text("\(ungroupedApplications.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    categoryActions(applications: filteredUngroupedApplications, processRoutes: [], currentGroupID: nil)
                    Button("Добавить программы", systemImage: "plus") {
                        isUngroupedExpanded = true
                        chooseApplications(toGroup: nil)
                    }
                }
                if isUngroupedExpanded || !programSearch.isEmpty {
                    ForEach(filteredUngroupedApplications) { application in
                        applicationEditor(application, traffic: applicationTraffic[application.id] ?? TrafficBytes())
                    }
                    if ungroupedApplications.isEmpty {
                        emptyHint("Здесь можно назначить личный профиль или использовать общий маршрут.")
                    }
                }
            }
            .padding(12)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var ungroupedApplications: [RoutedApplication] {
        store.configuration.applications.filter { application in
            guard let groupID = application.groupID else { return true }
            return !store.configuration.groups.contains { $0.id == groupID }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var filteredUngroupedApplications: [RoutedApplication] {
        ungroupedApplications.filter { applicationMatchesSearch($0, query: programSearch) }
    }

    @MainActor
    private func refreshApplicationTraffic() {
        trafficCalculationGeneration += 1
        let generation = trafficCalculationGeneration
        let snapshot = traffic.state
        let live = traffic.live
        let applications = store.configuration.applications
        let today = TrafficStatistics.todayString()
        Task {
            let totals = await Task.detached(priority: .utility) {
                TrafficStatistics.totals(snapshot: snapshot, live: live, applications: applications,
                                         period: .all, today: today).applications
            }.value
            guard trafficCalculationGeneration == generation else { return }
            applicationTraffic = totals
        }
    }

    private func groupCard(_ group: RoutingGroup, applicationTraffic: [UUID: TrafficBytes]) -> some View {
        let query = group.displayName.localizedCaseInsensitiveContains(programSearch) ? "" : programSearch
        let members = store.configuration.applications
            .filter { $0.groupID == group.id && applicationMatchesSearch($0, query: query) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let routes = store.configuration.savedProcessRoutes
            .filter { $0.groupID == group.id && matchesSearch(processName($0), path: $0.executablePath, query: query) }
            .sorted { processName($0).localizedStandardCompare(processName($1)) == .orderedAscending }
        let entries = (members.map(GroupEntry.application) + routes.map(GroupEntry.process))
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let appCount = store.configuration.applications.filter { $0.groupID == group.id }.count
        let processCount = store.configuration.savedProcessRoutes.filter { $0.groupID == group.id }.count
        let localPermissions = group.id == RoutingConfiguration.savedProcessGroupID
            ? standaloneLocalPermissions : []
        let localEntries = localPermissions.filter {
            matchesSearch(URL(fileURLWithPath: $0.executablePath).lastPathComponent, path: $0.executablePath, query: query)
        }
        let entryCount = appCount + processCount + localPermissions.count
        let isCollapsed = !expandedGroupIDs.contains(group.id) && (programSearch.isEmpty || (entries.isEmpty && localEntries.isEmpty))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    if isCollapsed { expandedGroupIDs.insert(group.id) }
                    else { expandedGroupIDs.remove(group.id) }
                } label: {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .frame(width: 14)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCollapsed ? "Развернуть группу" : "Свернуть группу")
                Circle().fill(group.color.displayColor).frame(width: 12, height: 12)
                Text(group.displayName)
                    .font(.headline)
                    .foregroundStyle(group.color.displayColor)
                    .lineLimit(1)
                Text("\(entryCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(groupRouteTitle(group))
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(group.color.displayColor.opacity(0.13), in: Capsule())
                Spacer(minLength: 4)
                categoryActions(applications: members, processRoutes: routes, currentGroupID: group.id)
                Button { chooseApplications(toGroup: group.id) } label: {
                    Image(systemName: "plus")
                }
                .help("Добавить программы в группу")
                .accessibilityLabel("Добавить программы в группу")
                Button { editingGroupID = group.id } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                    .help("Изменить группу")
                    .accessibilityLabel("Изменить группу")
                    .popover(isPresented: Binding(
                        get: { editingGroupID == group.id },
                        set: { if !$0 { editingGroupID = nil } }
                    )) {
                        groupEditor(group)
                            .padding(16)
                            .frame(width: 350)
                    }
                if group.id != RoutingConfiguration.savedProcessGroupID {
                    Button(role: .destructive) { store.removeGroup(group) } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Удалить группу; программы останутся в разделе «Без группы»")
                }
            }
            if !isCollapsed {
                if entries.isEmpty && localEntries.isEmpty { emptyHint("Добавьте программы в группу.") }
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(entries) { entry in
                        switch entry {
                        case .application(let application):
                            applicationEditor(application, traffic: applicationTraffic[application.id] ?? TrafficBytes())
                        case .process(let route): savedProcessRow(route)
                        }
                    }
                    ForEach(localEntries) { localPermissionRow($0) }
                }
            }
        }
        .padding(12)
        .background(group.color.displayColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(group.color.displayColor.opacity(0.3)))
    }

    private var standaloneLocalPermissions: [LocalNetworkPermission] {
        guard (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) >= 28 else { return [] }
        let registered = Set((store.configuration.applications.map(\.executablePath)
            + store.configuration.savedProcessRoutes.map(\.executablePath)).map {
                LocalNetworkPermission(executablePath: $0)
            })
        return store.configuration.localNetworkPermissions.filter { $0.parentID == nil && !registered.contains($0) }
    }

    private func localPermissionRow(_ permission: LocalNetworkPermission) -> some View {
        HStack {
            Text(URL(fileURLWithPath: permission.executablePath).lastPathComponent)
                .help(permission.executablePath)
            localPermissionToggle(permission.executablePath, parentID: permission.parentID)
        }
        .controlSize(.small)
    }

    private func localPermissionToggle(_ path: String, parentID: UUID? = nil) -> some View {
        let permission = LocalNetworkPermission(parentID: parentID, executablePath: path)
        return Toggle("Доступ к локальной сети напрямую", isOn: Binding(
            get: { store.configuration.localNetworkPermissions.contains(permission) },
            set: { enabled in
                do { try store.setLocalNetworkAccess(enabled, executablePath: path, parentID: parentID) }
                catch { store.reportRuntimeError(error.localizedDescription) }
            }
        )).controlSize(.small)
    }

    private func savedProcessRow(_ route: SavedProcessRoute) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                selectionButton(route.id, in: $selectedProcessRouteIDs)
                Image(nsImage: processIcon(route))
                    .resizable().frame(width: 24, height: 24)
                Text(processName(route)).fontWeight(.medium)
                Spacer()
                Toggle("Enable route", isOn: Binding(
                    get: { store.configuration.savedProcessRoutes.first(where: { $0.id == route.id })?.enabled ?? false },
                    set: { store.setProcessRouteEnabled(route.id, enabled: $0) }
                ))
                .labelsHidden()
                .disabled(!FileManager.default.isExecutableFile(atPath: route.executablePath))
                Picker("Category", selection: Binding(
                    get: { store.configuration.savedProcessRoutes.first(where: { $0.id == route.id })?.groupID },
                    set: { store.updateProcessRoutes(ids: [route.id], groupID: $0) }
                )) {
                    ForEach(store.configuration.groups) { group in
                        Text(group.displayName).tag(Optional(group.id))
                    }
                }
                .frame(width: 170)
                if route.groupID.flatMap({ id in store.configuration.groups.first(where: { $0.id == id }) })?.usesIndividualRoutes ?? true {
                    Picker("Route", selection: Binding(
                        get: { store.configuration.savedProcessRoutes.first(where: { $0.id == route.id })?.route ?? route.route },
                        set: { store.updateProcessRoutes(ids: [route.id], route: $0) }
                    )) {
                        if case .outbound(let selectedTag) = route.route,
                           !store.outboundTags.contains(selectedTag) {
                            Text("\(selectedTag) · missing").tag(route.route)
                        }
                        ForEach(store.outboundTags, id: \.self) { tag in
                            Text(store.configuration.outboundDisplayName(for: tag)).tag(DefaultRoute.outbound(tag))
                        }
                        Text("This Mac only").tag(DefaultRoute.localOnly)
                        Text("Block public internet").tag(DefaultRoute.block)
                    }
                    .frame(width: 165)
                } else {
                    Text("Uses group route").font(.caption).foregroundStyle(.secondary)
                }
                Button(role: .destructive) {
                    store.updateProcessRoutes(ids: [route.id], remove: true)
                    selectedProcessRouteIDs.remove(route.id)
                } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
            }
            Text(route.executablePath)
                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            Toggle("Ask for child process routes", isOn: Binding(
                get: { store.configuration.savedProcessRoutes.first(where: { $0.id == route.id })?.askChildCommands ?? false },
                set: { store.setProcessRouteChildPrompt(route.id, enabled: $0) }
            ))
            .controlSize(.small)
            .help("On uses routes saved for this parent. Off uses routes from the shared list.")
            if (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) >= 28 {
                localPermissionToggle(route.executablePath)
            } else if (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) < 20 {
                Toggle("Allow local networks directly", isOn: Binding(
                    get: { store.configuration.savedProcessRoutes.first(where: { $0.id == route.id })?.allowLocalNetwork ?? false },
                    set: { store.setProcessRouteLocalAccess(route.id, enabled: $0) }
                ))
                .controlSize(.small)
            }
            childCommandChoicesView(parentID: route.id, promptsEnabled: route.askChildCommands)
            if !FileManager.default.isExecutableFile(atPath: route.executablePath) {
                Button("Locate executable…") { chooseProcessRouteReplacement(for: route) }
                    .font(.caption)
            }
        }
        .padding(9)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func categoryActions(applications: [RoutedApplication], processRoutes: [SavedProcessRoute],
                                 currentGroupID: UUID?) -> some View {
        let appIDs = Set(applications.map(\.id))
        let routeIDs = Set(processRoutes.map(\.id))
        let selectedApps = selectedApplicationIDs.intersection(appIDs)
        let selectedRoutes = selectedProcessRouteIDs.intersection(routeIDs)
        return HStack(spacing: 4) {
            Button("Select all found") {
                selectedApplicationIDs.formUnion(appIDs)
                selectedProcessRouteIDs.formUnion(routeIDs)
            }
            .disabled(appIDs.isEmpty && routeIDs.isEmpty)
            if !selectedApps.isEmpty || !selectedRoutes.isEmpty {
                Menu("Selected \(selectedApps.count + selectedRoutes.count)") {
                    Menu("Move to") {
                        if currentGroupID != nil && (currentGroupID != RoutingConfiguration.savedProcessGroupID || selectedRoutes.isEmpty) {
                            Button("Without group") {
                                store.updateCategoryItems(applicationIDs: selectedApps,
                                                          processRouteIDs: selectedRoutes,
                                                          groupID: nil, remove: false)
                                selectedApplicationIDs.subtract(selectedApps)
                                selectedProcessRouteIDs.subtract(selectedRoutes)
                            }
                        }
                        ForEach(store.configuration.groups.filter { $0.id != currentGroupID }) { group in
                            Button(group.displayName) {
                                store.updateCategoryItems(applicationIDs: selectedApps,
                                                          processRouteIDs: selectedRoutes,
                                                          groupID: group.id, remove: false)
                                selectedApplicationIDs.subtract(selectedApps)
                                selectedProcessRouteIDs.subtract(selectedRoutes)
                            }
                        }
                    }
                    Button("Delete selected", role: .destructive) {
                        store.updateCategoryItems(applicationIDs: selectedApps,
                                                  processRouteIDs: selectedRoutes,
                                                  groupID: nil, remove: true)
                        selectedApplicationIDs.subtract(selectedApps)
                        selectedProcessRouteIDs.subtract(selectedRoutes)
                    }
                }
            }
        }
        .controlSize(.small)
    }

    private func categoryDisclosureButton(isExpanded: Binding<Bool>, title: String) -> some View {
        Button {
            isExpanded.wrappedValue.toggle()
        } label: {
            Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                .frame(width: 14)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(isExpanded.wrappedValue ? "Collapse" : "Expand") \(title)")
    }

    private func selectionButton(_ id: UUID, in selection: Binding<Set<UUID>>) -> some View {
        Button {
            var value = selection.wrappedValue
            if value.contains(id) { value.remove(id) } else { value.insert(id) }
            selection.wrappedValue = value
        } label: {
            Image(systemName: selection.wrappedValue.contains(id) ? "checkmark.square.fill" : "square")
        }
        .buttonStyle(.plain)
        .accessibilityLabel(selection.wrappedValue.contains(id) ? "Deselect" : "Select")
    }

    private func processName(_ route: SavedProcessRoute) -> String {
        URL(fileURLWithPath: route.executablePath).lastPathComponent
    }

    private func processIcon(_ route: SavedProcessRoute) -> NSImage {
        if let cached = RoutingIconCache.icons.object(forKey: route.executablePath as NSString) {
            return cached
        }
        var candidate = URL(fileURLWithPath: "/")
        for component in URL(fileURLWithPath: route.executablePath).pathComponents.dropFirst() {
            candidate.appendPathComponent(component)
            if component.lowercased().hasSuffix(".app"), Bundle(url: candidate)?.executableURL != nil {
                let icon = RoutingIconCache.icon(for: candidate.path)
                RoutingIconCache.icons.setObject(icon, forKey: route.executablePath as NSString)
                return icon
            }
        }
        return RoutingIconCache.icon(for: route.executablePath)
    }

    private func chooseProcessRouteReplacement(for route: SavedProcessRoute) {
        let panel = NSOpenPanel()
        panel.title = String(format: AppLanguage.localized("Locate %@"), processName(route))
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        processRouteError = store.relinkProcessRoute(route.id, to: url)
    }

    private func matchesSearch(_ name: String, path: String, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || name.localizedStandardContains(trimmed) || path.localizedStandardContains(trimmed)
    }

    private func applicationMatchesSearch(_ application: RoutedApplication, query: String) -> Bool {
        matchesSearch(application.name, path: application.executablePath, query: query)
            || store.configuration.childCommandChoices.contains {
                $0.applicationID == application.id
                    && matchesSearch(URL(fileURLWithPath: $0.executablePath).lastPathComponent,
                                     path: $0.executablePath, query: query)
            }
    }

    private func groupEditor(_ group: RoutingGroup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Изменить группу").font(.headline)
            TextField("Название группы", text: groupBinding(group, \.name))
            Picker("Цвет", selection: groupBinding(group, \.color)) {
                ForEach(RoutingGroupColor.allCases, id: \.self) { color in
                    Text(AppLanguage.localized(color.title)).tag(color)
                }
            }
            if group.id == RoutingConfiguration.savedProcessGroupID {
                Text("Individual routes").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("Маршрут", selection: groupBinding(group, \.profileID)) {
                    Text("Общий маршрут").tag(UUID?.none)
                    ForEach(store.configuration.profiles) { profile in
                        Text(profile.displayName).tag(Optional(profile.id))
                    }
                }
            }
            Text(group.usesIndividualRoutes
                 ? "Each member keeps its own route."
                 : "The group route applies to apps and IPs without a personal profile.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func groupRouteTitle(_ group: RoutingGroup) -> String {
        if group.usesIndividualRoutes { return AppLanguage.localized("Individual routes") }
        guard let profileID = group.profileID else { return defaultRouteTitle }
        guard let profile = store.configuration.profiles.first(where: { $0.id == profileID }) else {
            return "Профиль не найден"
        }
        return profile.displayName
    }

    private var defaultRouteTitle: String {
        switch store.selectedDefaultRoute {
        case .outbound(let tag): return "Общий · \(store.configuration.outboundDisplayName(for: tag))"
        case .localOnly: return "Общий · Только этот Mac"
        case .block: return "Общий · Без сети"
        }
    }

    private func applicationEditor(_ application: RoutedApplication, traffic bytes: TrafficBytes) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                selectionButton(application.id, in: $selectedApplicationIDs)
                Image(nsImage: RoutingIconCache.icon(for: application.bundlePath))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                Text(application.name).fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("↓ \(ByteCountFormatter.string(fromByteCount: bytes.download, countStyle: .file))  ↑ \(ByteCountFormatter.string(fromByteCount: bytes.upload, countStyle: .file))")
                        .font(.caption.monospacedDigit())
                    let rate = traffic.applicationRates[application.id] ?? TrafficBytes()
                    Text("↓ \(ByteCountFormatter.string(fromByteCount: rate.download, countStyle: .file))/s  ↑ \(ByteCountFormatter.string(fromByteCount: rate.upload, countStyle: .file))/s")
                        .font(.caption2.monospacedDigit())
                }
                .foregroundStyle(.secondary)
                .fixedSize()
                .help("Total traffic across all routes since the last reset; current transfer rate below.")
                Button("Reset counter", systemImage: "arrow.counterclockwise") {
                    trafficResetApplication = application
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(bytes.upload == 0 && bytes.download == 0)
                Toggle("Enable route", isOn: applicationBinding(application, \.enabled))
                    .labelsHidden()
                    .help("Enable routing for this application")
                Button("Запустить") { store.launch(application) }
                    .disabled(!application.enabled || application.bundleIdentifier == RoutingStore.selfBundleIdentifier)
                if application.bundleIdentifier != RoutingStore.selfBundleIdentifier {
                    Button(role: .destructive) { store.removeApplication(application) } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Text(application.executablePath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if application.bundleIdentifier == RoutingStore.selfBundleIdentifier,
               !store.configuration.selfProxySeeded {
                Text("Добавьте outbound proxy в конфигурацию sing-box: он будет назначен ipFeat автоматически.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !FileManager.default.fileExists(atPath: application.bundlePath) {
                Button("Найти программу…") { chooseReplacement(for: application) }
                    .font(.caption)
            }

            HStack {
                Picker("Группа", selection: applicationBinding(application, \.groupID)) {
                    Text("Без группы").tag(UUID?.none)
                    ForEach(store.configuration.groups) { group in
                        Text(group.displayName).tag(Optional(group.id))
                    }
                }
                Picker("Личный профиль", selection: applicationBinding(application, \.profileID)) {
                    Text("Общий маршрут").tag(UUID?.none)
                    ForEach(store.configuration.profiles) { profile in
                        Text(profile.displayName).tag(Optional(profile.id))
                    }
                }
                Toggle("Запускать после готовности сети", isOn: applicationBinding(application, \.launchAfterEngineReady))
            }
            .controlSize(.small)

            if (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) >= 28 {
                localPermissionToggle(application.executablePath)
            } else if (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) < 20 {
                Toggle("Доступ к локальной сети напрямую", isOn: applicationBinding(application, \.allowLocalNetwork))
                    .controlSize(.small)
                    .help("Для этой программы локальные IPv4 идут через сеть Mac при любом выбранном маршруте. Публичные адреса следуют маршруту программы или группы.")
            }

            if application.bundleIdentifier != RoutingStore.selfBundleIdentifier {
                Toggle("Спрашивать маршрут для дочерних команд", isOn: applicationBinding(application, \.askChildCommands))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help("On uses routes saved for this parent. Off uses routes from the shared list.")
                childCommandChoicesView(parentID: application.id, promptsEnabled: application.askChildCommands)
            }

        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func childCommandChoicesView(parentID: UUID, promptsEnabled: Bool) -> some View {
        let choices = store.configuration.childCommandChoices.filter { $0.applicationID == parentID }
        let localOnlyPermissions = store.configuration.localNetworkPermissions.filter { permission in
            permission.parentID == parentID && !choices.contains {
                permission.matches(parentID: parentID, executablePath: $0.executablePath)
            }
        }
        return VStack(alignment: .leading, spacing: 5) {
            if promptsEnabled {
                Text("At the first IPv4 connection of an unknown child process, ipFeat asks for its route and saves the answer.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(choices
                .sorted { URL(fileURLWithPath: $0.executablePath).lastPathComponent.localizedStandardCompare(
                    URL(fileURLWithPath: $1.executablePath).lastPathComponent) == .orderedAscending }) { choice in
                HStack {
                    Text(URL(fileURLWithPath: choice.executablePath).lastPathComponent)
                        .font(.caption.monospaced())
                    Picker("Route", selection: Binding(
                        get: { store.configuration.childCommandChoices.first(where: { $0.id == choice.id })?.route ?? choice.route },
                        set: { store.saveChildCommandChoice(applicationID: parentID,
                                                             executablePath: choice.executablePath, route: $0) }
                    )) {
                        ForEach(store.outboundTags, id: \.self) { tag in
                            Text(store.configuration.outboundDisplayName(for: tag)).tag(DefaultRoute.outbound(tag))
                        }
                        if choice.route == .outbound(SingBoxConfigurationGenerator.localDirectTag) {
                            Text("Direct local route").tag(choice.route)
                        }
                        Text("This Mac only").tag(DefaultRoute.localOnly)
                        Text("No network").tag(DefaultRoute.block)
                    }
                    if (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) >= 28 {
                        localPermissionToggle(choice.executablePath, parentID: parentID)
                    } else if (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) < 20 {
                        Toggle("Local networks", isOn: Binding(
                            get: { store.configuration.childCommandChoices.first(where: { $0.id == choice.id })?.allowLocalNetwork ?? true },
                            set: { store.saveChildCommandChoice(applicationID: parentID,
                                                                 executablePath: choice.executablePath,
                                                                 route: choice.route, allowLocalNetwork: $0) }
                        ))
                        .controlSize(.small)
                    }
                    Button(role: .destructive) { store.removeChildCommandChoice(choice) } label: {
                        Image(systemName: "trash")
                    }.buttonStyle(.borderless)
                }
                .controlSize(.small)
            }
            if (LocalSingBoxPatch.activeRevision ?? LocalSingBoxPatch.latestRevision) >= 28 {
                ForEach(localOnlyPermissions) { localPermissionRow($0) }
            }
        }
    }

    private func chooseApplications(toGroup groupID: UUID?) {
        let panel = NSOpenPanel()
        panel.title = AppLanguage.localized("Выберите программы")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let errors = store.addApplications(at: panel.urls, toGroup: groupID)
        addError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    private func chooseReplacement(for application: RoutedApplication) {
        let panel = NSOpenPanel()
        panel.title = String(format: AppLanguage.localized("Найдите %@"), application.name)
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addError = store.relinkApplication(application, to: url)
    }

    private func profileBinding<Value>(_ profile: RoutingProfile, _ keyPath: WritableKeyPath<RoutingProfile, Value>) -> Binding<Value> {
        Binding(
            get: { store.configuration.profiles.first(where: { $0.id == profile.id })?[keyPath: keyPath] ?? profile[keyPath: keyPath] },
            set: { value in
                var updated = store.configuration.profiles.first(where: { $0.id == profile.id }) ?? profile
                updated[keyPath: keyPath] = value
                store.updateProfile(updated)
            }
        )
    }

    private func groupBinding<Value>(_ group: RoutingGroup, _ keyPath: WritableKeyPath<RoutingGroup, Value>) -> Binding<Value> {
        Binding(
            get: { store.configuration.groups.first(where: { $0.id == group.id })?[keyPath: keyPath] ?? group[keyPath: keyPath] },
            set: { value in
                var updated = store.configuration.groups.first(where: { $0.id == group.id }) ?? group
                updated[keyPath: keyPath] = value
                store.updateGroup(updated)
            }
        )
    }

    private func applicationBinding<Value>(_ app: RoutedApplication, _ keyPath: WritableKeyPath<RoutedApplication, Value>) -> Binding<Value> {
        Binding(
            get: { store.configuration.applications.first(where: { $0.id == app.id })?[keyPath: keyPath] ?? app[keyPath: keyPath] },
            set: { value in
                var updated = store.configuration.applications.first(where: { $0.id == app.id }) ?? app
                updated[keyPath: keyPath] = value
                store.updateApplication(updated)
            }
        )
    }

    private func redirectBinding<Value>(_ redirect: ApplicationRedirect, _ keyPath: WritableKeyPath<ApplicationRedirect, Value>) -> Binding<Value> {
        Binding(
            get: { store.configuration.redirects.first(where: { $0.id == redirect.id })?[keyPath: keyPath] ?? redirect[keyPath: keyPath] },
            set: { value in
                var updated = store.configuration.redirects.first(where: { $0.id == redirect.id }) ?? redirect
                updated[keyPath: keyPath] = value
                store.updateRedirect(updated)
            }
        )
    }

    private func emptyHint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
    }
}

extension RoutingGroupColor {
    var displayColor: Color {
        switch self {
        case .blue: return .blue
        case .green: return .green
        case .orange: return .orange
        case .purple: return .purple
        case .red: return .red
        case .teal: return .teal
        }
    }
}
