import Foundation

enum RoutingProfileKind: String, Codable, Sendable {
    case outbound
    case block
    case localOnly
    case localNetwork
}

enum DefaultRoute: Codable, Hashable, Sendable {
    case outbound(String)
    case localOnly
    case block
}

struct RoutingProfile: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var outboundTag: String
    var kind: RoutingProfileKind
    var legacyInterfaceName: String?
    var legacyOutboundJSON: String?

    init(id: UUID = UUID(), name: String = "Новый профиль", outboundTag: String = "", kind: RoutingProfileKind = .outbound) {
        self.id = id
        self.name = name
        self.outboundTag = outboundTag
        self.kind = kind
        legacyInterfaceName = nil
        legacyOutboundJSON = nil
    }

    // Reads configurations created by the first version too. RoutingStore assigns
    // a valid tag after loading when the old model has no outboundTag field.
    private enum CodingKeys: String, CodingKey { case id, name, outboundTag, kind, interfaceName, outboundJSON }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        outboundTag = try values.decodeIfPresent(String.self, forKey: .outboundTag) ?? ""
        kind = try values.decodeIfPresent(RoutingProfileKind.self, forKey: .kind) ?? .outbound
        legacyInterfaceName = try values.decodeIfPresent(String.self, forKey: .interfaceName)
        legacyOutboundJSON = try values.decodeIfPresent(String.self, forKey: .outboundJSON)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(outboundTag, forKey: .outboundTag)
        try values.encode(kind, forKey: .kind)
    }


    static let block = RoutingProfile(id: UUID(uuidString: "8BB858BB-93AB-4D83-B325-26D45EF0B001")!, name: "Без сети", kind: .block)
    static let localOnly = RoutingProfile(id: UUID(uuidString: "8BB858BB-93AB-4D83-B325-26D45EF0B002")!, name: "Только этот Mac", kind: .localOnly)
    static let localNetwork = RoutingProfile(id: UUID(uuidString: "8BB858BB-93AB-4D83-B325-26D45EF0B003")!, name: "Локальная сеть", kind: .localNetwork)

    var isBuiltIn: Bool { kind != .outbound }
    var displayName: String { isBuiltIn ? AppLanguage.localized(name) : name }
}

struct RoutingGroup: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var profileID: UUID?
    var color: RoutingGroupColor = .blue
    var usesIndividualRoutes = false

    var displayName: String {
        id == RoutingConfiguration.savedProcessGroupID && name == "Saved from route prompts"
            ? AppLanguage.localized(name) : name
    }

    private enum CodingKeys: String, CodingKey { case id, name, profileID, color, usesIndividualRoutes }

    init(id: UUID = UUID(), name: String, profileID: UUID?, color: RoutingGroupColor = .blue,
         usesIndividualRoutes: Bool = false) {
        self.id = id
        self.name = name
        self.profileID = profileID
        self.color = color
        self.usesIndividualRoutes = usesIndividualRoutes
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        profileID = try values.decodeIfPresent(UUID.self, forKey: .profileID)
        color = try values.decodeIfPresent(RoutingGroupColor.self, forKey: .color) ?? .blue
        usesIndividualRoutes = try values.decodeIfPresent(Bool.self, forKey: .usesIndividualRoutes) ?? false
    }
}

enum RoutingGroupColor: String, CaseIterable, Codable, Sendable {
    case blue, green, orange, purple, red, teal

    var title: String {
        switch self {
        case .blue: return "Синий"
        case .green: return "Зелёный"
        case .orange: return "Оранжевый"
        case .purple: return "Фиолетовый"
        case .red: return "Красный"
        case .teal: return "Бирюзовый"
        }
    }
}

struct RoutedApplication: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var bundlePath: String
    var executablePath: String
    var bundleIdentifier: String?
    var groupID: UUID?
    var profileID: UUID?
    var enabled: Bool
    var launchAfterEngineReady: Bool
    var allowLocalNetwork = false
    var routeSavedFromPrompt = false
    var askChildCommands = false

    private enum CodingKeys: String, CodingKey {
        case id, name, bundlePath, executablePath, bundleIdentifier, groupID, profileID
        case enabled, launchAfterEngineReady, allowLocalNetwork, askChildCommands, routeSavedFromPrompt
    }

    init(id: UUID, name: String, bundlePath: String, executablePath: String,
         bundleIdentifier: String?, groupID: UUID?, profileID: UUID?, enabled: Bool,
         launchAfterEngineReady: Bool, allowLocalNetwork: Bool = false, askChildCommands: Bool = false) {
        self.id = id
        self.name = name
        self.bundlePath = bundlePath
        self.executablePath = executablePath
        self.bundleIdentifier = bundleIdentifier
        self.groupID = groupID
        self.profileID = profileID
        self.enabled = enabled
        self.launchAfterEngineReady = launchAfterEngineReady
        self.allowLocalNetwork = allowLocalNetwork
        self.askChildCommands = askChildCommands
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        bundlePath = try values.decode(String.self, forKey: .bundlePath)
        executablePath = try values.decode(String.self, forKey: .executablePath)
        bundleIdentifier = try values.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        groupID = try values.decodeIfPresent(UUID.self, forKey: .groupID)
        profileID = try values.decodeIfPresent(UUID.self, forKey: .profileID)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        launchAfterEngineReady = try values.decodeIfPresent(Bool.self, forKey: .launchAfterEngineReady) ?? false
        routeSavedFromPrompt = try values.decodeIfPresent(Bool.self, forKey: .routeSavedFromPrompt) ?? false
        allowLocalNetwork = try values.decodeIfPresent(Bool.self, forKey: .allowLocalNetwork) ?? false
        askChildCommands = try values.decodeIfPresent(Bool.self, forKey: .askChildCommands) ?? false
    }
}

struct ChildCommandChoice: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var applicationID: UUID
    var executablePath: String
    var route: DefaultRoute
    var allowLocalNetwork: Bool? = nil
}

struct SavedProcessRoute: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var executablePath: String
    var route: DefaultRoute
    var groupID: UUID? = nil
    var enabled = true
    var askChildCommands = true
    var allowLocalNetwork = true

    private enum CodingKeys: String, CodingKey { case id, executablePath, route, groupID, enabled, askChildCommands, allowLocalNetwork }

    init(id: UUID = UUID(), executablePath: String, route: DefaultRoute,
         groupID: UUID? = nil, enabled: Bool = true, askChildCommands: Bool = true,
         allowLocalNetwork: Bool = true) {
        self.id = id
        self.executablePath = executablePath
        self.route = route
        self.groupID = groupID
        self.enabled = enabled
        self.askChildCommands = askChildCommands
        self.allowLocalNetwork = allowLocalNetwork
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        executablePath = try values.decode(String.self, forKey: .executablePath)
        route = try values.decode(DefaultRoute.self, forKey: .route)
        groupID = try values.decodeIfPresent(UUID.self, forKey: .groupID)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        askChildCommands = try values.decodeIfPresent(Bool.self, forKey: .askChildCommands) ?? false
        allowLocalNetwork = try values.decodeIfPresent(Bool.self, forKey: .allowLocalNetwork) ?? true
    }
}

struct RoutedCommand: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var executablePath: String
    var profileID: UUID?
    var enabled: Bool
    var allowLocalNetwork: Bool

    init(id: UUID = UUID(), name: String, executablePath: String,
         profileID: UUID? = nil, enabled: Bool = true, allowLocalNetwork: Bool = true) {
        self.id = id
        self.name = name
        self.executablePath = executablePath
        self.profileID = profileID
        self.enabled = enabled
        self.allowLocalNetwork = allowLocalNetwork
    }
}

struct ApplicationRedirect: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var applicationID: UUID?
    var sourceDomain: String
    var sourcePort: Int
    var targetAddress: String
    var targetPort: Int
    var enabled: Bool
}

struct DomainRouteRule: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var pattern: String
    var outboundTag: String
    var enabled = true

    var normalizedPattern: String {
        let value = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.hasSuffix(".") ? String(value.dropLast()) : value
    }

    func matchFields() throws -> [String: Any] {
        let value = normalizedPattern
        let wildcard = value.hasPrefix("*.")
        let name = wildcard ? String(value.dropFirst(2)) : value
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard !name.isEmpty, labels.allSatisfy({ label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-") &&
            label.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }
        }), name.count <= 253, !name.contains("*") else {
            throw RoutingConfigurationError.invalidMainConfiguration("Invalid domain pattern: \(pattern)")
        }
        return wildcard ? ["domain_suffix": ["." + name]] : ["domain": [name]]
    }
}

struct SavedIPRoute: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var address: String
    var groupID = RoutingConfiguration.savedProcessGroupID
    var profileID: UUID?
    var enabled = true

    static func isIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            guard let number = UInt8(part) else { return false }
            return String(number) == part
        }
    }
}

struct LocalNetworkPermission: Codable, Equatable, Hashable, Identifiable, Sendable {
    var parentID: UUID?
    var executablePath: String

    var id: Self { self }

    init(parentID: UUID? = nil, executablePath: String) {
        self.parentID = parentID
        self.executablePath = URL(fileURLWithPath: executablePath).standardizedFileURL.resolvingSymlinksInPath().path
    }

    func matches(parentID: UUID?, executablePath: String) -> Bool {
        self == Self(parentID: parentID, executablePath: executablePath)
    }
}

enum RoutingPriorityLayer: String, Codable, CaseIterable, Identifiable, Sendable {
    case personalIP
    case commands
    case personalApplication
    case ipGroup
    case applicationGroup

    var id: Self { self }

    static func normalized(_ order: [Self]) -> [Self] {
        var seen: Set<Self> = []
        return (order + allCases).filter { seen.insert($0).inserted }
    }
}

struct RoutingConfiguration: Codable, Equatable, Sendable {
    static let savedProcessGroupID = UUID(uuidString: "8BB858BB-93AB-4D83-B325-26D45EF0B004")!

    var profiles: [RoutingProfile] = []
    var groups: [RoutingGroup] = []
    var applications: [RoutedApplication] = []
    var commands: [RoutedCommand] = []
    var childCommandChoices: [ChildCommandChoice] = []
    var savedProcessRoutes: [SavedProcessRoute] = []
    var savedIPRoutes: [SavedIPRoute] = []
    var localNetworkPermissions: [LocalNetworkPermission] = []
    var savedProcessChildPromptsMigrated = false
    var singBoxAlwaysOn = true
    var serviceStartsAtBoot = true
    var globalStartupKillSwitch = true
    var askUnknownProcesses = false
    var promptLocalIPv4Connections = false
    var controlUnattributedConnections = false
    var promptEveryConnection = false
    var interceptionPromptConfigured = false
    var dynamicLocalRouting = true
    var detailedNetworkLog = false
    var mainConfigurationJSON = Self.defaultMainConfigurationJSON
    var defaultRoute: DefaultRoute?
    var webKitProfileID: UUID?
    // Decoding old settings: an enabled switch means the profile using `proxy`.
    var webKitProxyEnabled = false
    var selfProxySeeded = false
    var redirects: [ApplicationRedirect] = []
    var domainRules: [DomainRouteRule] = []
    var routingPriorityOrder = RoutingPriorityLayer.allCases
    var clientConnections: [ClientConnection] = []
    var usesManagedServerConfiguration = true

    mutating func ensureSavedProcessGroup() {
        if !savedProcessChildPromptsMigrated {
            for index in savedProcessRoutes.indices {
                savedProcessRoutes[index].askChildCommands = true
            }
            savedProcessChildPromptsMigrated = true
        }
        if !groups.contains(where: { $0.id == Self.savedProcessGroupID }) {
            groups.insert(RoutingGroup(id: Self.savedProcessGroupID, name: "Saved from route prompts",
                                       profileID: nil, color: .purple, usesIndividualRoutes: true), at: 0)
        }
        if let index = groups.firstIndex(where: { $0.id == Self.savedProcessGroupID }) {
            groups[index].usesIndividualRoutes = true
            groups[index].profileID = nil
        }
        let knownGroupIDs = Set(groups.map(\.id))
        for index in savedProcessRoutes.indices {
            if let groupID = savedProcessRoutes[index].groupID, knownGroupIDs.contains(groupID) { continue }
            savedProcessRoutes[index].groupID = Self.savedProcessGroupID
        }
        for index in savedIPRoutes.indices where !knownGroupIDs.contains(savedIPRoutes[index].groupID) {
            savedIPRoutes[index].groupID = Self.savedProcessGroupID
        }
    }

    func effectiveProfileID(groupID: UUID?, profileID: UUID?) -> UUID? {
        profileID ?? groups.first(where: { $0.id == groupID && !$0.usesIndividualRoutes })?.profileID
    }

    func effectiveRoute(for entry: SavedIPRoute) -> DefaultRoute {
        let id = effectiveProfileID(groupID: entry.groupID, profileID: entry.profileID)
        guard let profile = profiles.first(where: { $0.id == id }) else {
            return SingBoxConfigurationGenerator.defaultRoute(for: self)
        }
        switch profile.kind {
        case .outbound: return .outbound(profile.outboundTag)
        case .block: return .block
        case .localOnly, .localNetwork: return .localOnly
        }
    }

    func outboundDisplayName(for tag: String) -> String {
        let matching = profiles.filter { $0.kind == .outbound && $0.outboundTag == tag }
        let preferred = matching.first { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.name != tag }
            ?? matching.first { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return preferred?.displayName ?? tag
    }

    private enum CodingKeys: String, CodingKey {
        case profiles, groups, applications, commands, childCommandChoices, savedProcessRoutes, savedIPRoutes, savedProcessChildPromptsMigrated
        case localNetworkPermissions
        case singBoxAlwaysOn, serviceStartsAtBoot
        case askUnknownProcesses, promptLocalIPv4Connections, controlUnattributedConnections
        case promptEveryConnection, interceptionPromptConfigured, dynamicLocalRouting, detailedNetworkLog
        case globalStartupKillSwitch, mainConfigurationJSON, defaultRoute, webKitProfileID, webKitProxyEnabled
        case selfProxySeeded, redirects, domainRules, routingPriorityOrder, clientConnections, usesManagedServerConfiguration
    }

    init(
        profiles: [RoutingProfile] = [],
        groups: [RoutingGroup] = [],
        applications: [RoutedApplication] = [],
        commands: [RoutedCommand] = [],
        singBoxAlwaysOn: Bool = true,
        serviceStartsAtBoot: Bool = true,
        globalStartupKillSwitch: Bool = true,
        askUnknownProcesses: Bool = false,
        promptLocalIPv4Connections: Bool = false,
        controlUnattributedConnections: Bool = false,
        promptEveryConnection: Bool = false,
        interceptionPromptConfigured: Bool = false,
        dynamicLocalRouting: Bool = true,
        mainConfigurationJSON: String = Self.defaultMainConfigurationJSON,
        redirects: [ApplicationRedirect] = [],
        defaultRoute: DefaultRoute? = nil,
        webKitProfileID: UUID? = nil,
        webKitProxyEnabled: Bool = false
    ) {
        self.profiles = profiles
        self.groups = groups
        self.applications = applications
        self.commands = commands
        self.singBoxAlwaysOn = singBoxAlwaysOn
        self.serviceStartsAtBoot = serviceStartsAtBoot
        self.globalStartupKillSwitch = globalStartupKillSwitch
        self.askUnknownProcesses = askUnknownProcesses
        self.promptLocalIPv4Connections = promptLocalIPv4Connections
        self.controlUnattributedConnections = controlUnattributedConnections
        self.promptEveryConnection = promptEveryConnection
        self.interceptionPromptConfigured = interceptionPromptConfigured
        self.dynamicLocalRouting = dynamicLocalRouting
        self.mainConfigurationJSON = mainConfigurationJSON
        self.usesManagedServerConfiguration = mainConfigurationJSON == Self.defaultMainConfigurationJSON
        self.defaultRoute = defaultRoute
        self.webKitProfileID = webKitProfileID
        self.webKitProxyEnabled = webKitProxyEnabled
        self.redirects = redirects
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        profiles = try values.decodeIfPresent([RoutingProfile].self, forKey: .profiles) ?? []
        groups = try values.decodeIfPresent([RoutingGroup].self, forKey: .groups) ?? []
        applications = try values.decodeIfPresent([RoutedApplication].self, forKey: .applications) ?? []
        commands = try values.decodeIfPresent([RoutedCommand].self, forKey: .commands) ?? []
        childCommandChoices = try values.decodeIfPresent([ChildCommandChoice].self, forKey: .childCommandChoices) ?? []
        savedProcessRoutes = try values.decodeIfPresent([SavedProcessRoute].self, forKey: .savedProcessRoutes) ?? []
        savedIPRoutes = try values.decodeIfPresent([SavedIPRoute].self, forKey: .savedIPRoutes) ?? []
        localNetworkPermissions = try values.decodeIfPresent([LocalNetworkPermission].self, forKey: .localNetworkPermissions)
            ?? (applications.filter(\.allowLocalNetwork).map { LocalNetworkPermission(executablePath: $0.executablePath) }
                + childCommandChoices.filter { $0.allowLocalNetwork == true }.map {
                    LocalNetworkPermission(parentID: $0.applicationID, executablePath: $0.executablePath)
                })
        savedProcessChildPromptsMigrated = try values.decodeIfPresent(Bool.self, forKey: .savedProcessChildPromptsMigrated) ?? false
        singBoxAlwaysOn = try values.decodeIfPresent(Bool.self, forKey: .singBoxAlwaysOn) ?? true
        serviceStartsAtBoot = try values.decodeIfPresent(Bool.self, forKey: .serviceStartsAtBoot) ?? true
        globalStartupKillSwitch = try values.decodeIfPresent(Bool.self, forKey: .globalStartupKillSwitch) ?? true
        askUnknownProcesses = try values.decodeIfPresent(Bool.self, forKey: .askUnknownProcesses) ?? false
        promptLocalIPv4Connections = try values.decodeIfPresent(Bool.self, forKey: .promptLocalIPv4Connections) ?? false
        controlUnattributedConnections = try values.decodeIfPresent(Bool.self, forKey: .controlUnattributedConnections) ?? false
        promptEveryConnection = try values.decodeIfPresent(Bool.self, forKey: .promptEveryConnection) ?? false
        interceptionPromptConfigured = try values.decodeIfPresent(Bool.self, forKey: .interceptionPromptConfigured) ?? false
        dynamicLocalRouting = try values.decodeIfPresent(Bool.self, forKey: .dynamicLocalRouting) ?? true
        detailedNetworkLog = try values.decodeIfPresent(Bool.self, forKey: .detailedNetworkLog) ?? false
        mainConfigurationJSON = try values.decodeIfPresent(String.self, forKey: .mainConfigurationJSON)
            ?? Self.defaultMainConfigurationJSON
        defaultRoute = try values.decodeIfPresent(DefaultRoute.self, forKey: .defaultRoute)
        webKitProfileID = try values.decodeIfPresent(UUID.self, forKey: .webKitProfileID)
        webKitProxyEnabled = try values.decodeIfPresent(Bool.self, forKey: .webKitProxyEnabled) ?? false
        selfProxySeeded = try values.decodeIfPresent(Bool.self, forKey: .selfProxySeeded) ?? false
        redirects = try values.decodeIfPresent([ApplicationRedirect].self, forKey: .redirects) ?? []
        domainRules = try values.decodeIfPresent([DomainRouteRule].self, forKey: .domainRules) ?? []
        let savedPriorityOrder = try values.decodeIfPresent([String].self, forKey: .routingPriorityOrder) ?? []
        routingPriorityOrder = RoutingPriorityLayer.normalized(savedPriorityOrder.compactMap(RoutingPriorityLayer.init(rawValue:)))
        clientConnections = try values.decodeIfPresent([ClientConnection].self, forKey: .clientConnections) ?? []
        usesManagedServerConfiguration = try values.decodeIfPresent(Bool.self, forKey: .usesManagedServerConfiguration) ?? false
    }

    static let defaultMainConfigurationJSON = """
    {
      "$schema": "https://sing-box.sagernet.org/schema.json",
      "log": {
        "level": "info",
        "timestamp": true
      },
      "dns": {
        "servers": [
          {
            "type": "local",
            "tag": "dns-default"
          }
        ],
        "final": "dns-default"
      },
      "outbounds": [
        {
          "type": "direct",
          "tag": "direct"
        }
      ],
      "route": {
        "rules": [],
        "final": "direct",
        "auto_detect_interface": true,
        "find_process": true,
        "default_domain_resolver": "dns-default"
      }
    }
    """
}

struct ClientConnection: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var outboundTag: String
    var serverIPv4: String
    var protocolName: String
    var singBoxVersion: String
    var createdAt = Date()
    var outboundJSON: String? = nil
    var nativeServerInstance: String? = nil
    var serverArchitecture: String? = nil
    var serverSSHPort: Int? = nil
    var installationVerified: Bool? = nil
    var installationCheckedAt: Date? = nil
}

struct ConfigurationRevision: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var date: Date
    var json: String
}

struct NetworkInterfaceOption: Identifiable, Hashable, Sendable {
    let name: String
    let displayName: String
    let addresses: [String]
    let isUp: Bool

    var id: String { name }
    var title: String { "\(displayName) (\(name))" }
}

enum RoutingConfigurationError: LocalizedError, Equatable {
    case missingProfile(String)
    case missingOutbound(String)
    case unknownOutbound(String)
    case invalidMainConfiguration(String)
    case invalidRedirect(String)
    case noExecutable(String)

    var errorDescription: String? {
        switch self {
        case .missingProfile(let app): return "Для \(app) не выбран профиль"
        case .missingOutbound(let profile): return "В профиле «\(profile)» не выбран outbound"
        case .unknownOutbound(let tag): return "В основной конфигурации не найден outbound «\(tag)»"
        case .invalidMainConfiguration(let reason): return "Ошибка основной конфигурации: \(reason)"
        case .invalidRedirect(let reason): return "Ошибка перенаправления: \(reason)"
        case .noExecutable(let app): return "Не найден исполняемый файл программы «\(app)»"
        }
    }
}
