import Foundation

struct TrafficBytes: Codable, Equatable, Sendable {
    var upload: Int64 = 0
    var download: Int64 = 0

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(upload: lhs.upload + rhs.upload, download: lhs.download + rhs.download)
    }

    func after(_ baseline: Self) -> Self {
        Self(upload: max(0, upload - baseline.upload), download: max(0, download - baseline.download))
    }
}

struct TrafficEntry: Codable, Equatable, Sendable {
    var day: String
    var route: String
    var paths: [String]
    var upload: Int64
    var download: Int64
    var bytes: TrafficBytes { TrafficBytes(upload: upload, download: download) }

    init(day: String, route: String, paths: [String], upload: Int64, download: Int64) {
        self.day = day
        self.route = route
        self.paths = paths
        self.upload = upload
        self.download = download
    }

    private enum CodingKeys: String, CodingKey { case day, route, paths, upload, download }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        day = try values.decode(String.self, forKey: .day)
        route = try values.decode(String.self, forKey: .route)
        paths = try values.decodeIfPresent([String].self, forKey: .paths) ?? []
        upload = try values.decode(Int64.self, forKey: .upload)
        download = try values.decode(Int64.self, forKey: .download)
    }
}

struct TrafficDocument: Codable, Equatable, Sendable {
    var version: Int
    var id: String
    var updatedAt: String
    var entries: [TrafficEntry]
}

struct TrafficSnapshot: Codable, Equatable, Sendable {
    var sources: [TrafficDocument] = []
    var routeResets: [String: [String: TrafficBytes]] = [:]
    var applicationResets: [String: [String: TrafficBytes]] = [:]
    var applicationPaths: [String: [String]] = [:]

    func valid() -> Bool {
        Set(sources.map(\.id)).count == sources.count && sources.allSatisfy { document in
            document.version == 1 && !document.id.isEmpty && document.entries.count <= 100_000 &&
            document.entries.allSatisfy {
                !$0.day.isEmpty && !$0.route.isEmpty && $0.upload >= 0 && $0.download >= 0
            }
        } && applicationPaths.values.allSatisfy { $0.count <= 32 && $0.allSatisfy { !$0.isEmpty } } &&
        [routeResets, applicationResets].allSatisfy { groups in
            groups.values.allSatisfy { days in
                days.values.allSatisfy { $0.upload >= 0 && $0.download >= 0 }
            }
        }
    }
}

enum TrafficPeriod: String, CaseIterable, Identifiable {
    case today, month, all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .today: return "Today"
        case .month: return "This month"
        case .all: return "All time"
        }
    }
    func includes(_ day: String, today: String) -> Bool {
        switch self {
        case .today: return day == today
        case .month: return day.hasPrefix(String(today.prefix(7)))
        case .all: return true
        }
    }
}

enum TrafficStatisticsError: LocalizedError {
    case invalidData
    var errorDescription: String? {
        AppLanguage.localized("Traffic statistics are damaged or use an unsupported format.")
    }
}

private enum TrafficRefreshOutcome: Sendable {
    case missing
    case unchanged
    case updated(TrafficDocument, [String: TrafficBytes], [UUID: TrafficBytes], Date)
    case failed(String)
}

@MainActor
final class TrafficStatistics: ObservableObject {
    static let shared = TrafficStatistics()
    @Published private(set) var live: TrafficDocument?
    @Published private(set) var state = TrafficSnapshot()
    @Published private(set) var error: String?
    @Published private(set) var routeRates: [String: TrafficBytes] = [:]
    @Published private(set) var applicationRates: [UUID: TrafficBytes] = [:]

    private static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ipFeat", isDirectory: true)
    private static let liveURL = directory.appendingPathComponent("traffic-stats.json")
    private static let stateURL = directory.appendingPathComponent("traffic-history.json")
    private var lastRefresh = Date()
    private var lastLive: TrafficDocument?
    private var stateIsValid = true
    private var refreshInProgress = false
    private var refreshGeneration = 0

    private init() {
        if FileManager.default.fileExists(atPath: Self.stateURL.path) {
            do {
                let loaded = try JSONDecoder().decode(TrafficSnapshot.self, from: Data(contentsOf: Self.stateURL))
                guard loaded.valid() else { throw TrafficStatisticsError.invalidData }
                state = loaded
            } catch {
                stateIsValid = false
                self.error = error.localizedDescription
            }
        }
        refreshInBackground(applications: [])
    }

    func refresh(applications: [RoutedApplication]) {
        refreshGeneration += 1
        do {
            guard FileManager.default.fileExists(atPath: Self.liveURL.path) else {
                live = nil
                routeRates = [:]
                applicationRates = [:]
                return
            }
            let current = try JSONDecoder().decode(TrafficDocument.self, from: Data(contentsOf: Self.liveURL))
            guard TrafficSnapshot(sources: [current]).valid() else { throw TrafficStatisticsError.invalidData }
            if let lastLive, lastLive.id == current.id, lastLive.updatedAt == current.updatedAt { return }
            let now = Date()
            let seconds = now.timeIntervalSince(lastRefresh)
            if let lastLive, lastLive.id == current.id, seconds > 0 {
                let previous = Self.aggregate(lastLive.entries, applications: applications,
                                              aliases: state.applicationPaths)
                let latest = Self.aggregate(current.entries, applications: applications,
                                            aliases: state.applicationPaths)
                var newRouteRates: [String: TrafficBytes] = [:]
                for (route, days) in latest.routes {
                    newRouteRates[route] = Self.rate(current: days, previous: previous.routes[route] ?? [:], seconds: seconds)
                }
                var newAppRates: [UUID: TrafficBytes] = [:]
                for (id, days) in latest.applications {
                    newAppRates[id] = Self.rate(current: days, previous: previous.applications[id] ?? [:], seconds: seconds)
                }
                routeRates = newRouteRates
                applicationRates = newAppRates
            } else {
                routeRates = [:]
                applicationRates = [:]
            }
            live = current
            lastLive = current
            lastRefresh = now
            if stateIsValid { error = nil }
        } catch { self.error = error.localizedDescription }
    }

    func refreshInBackground(applications: [RoutedApplication]) {
        guard !refreshInProgress else { return }
        refreshInProgress = true
        refreshGeneration += 1
        let generation = refreshGeneration
        let url = Self.liveURL
        let previous = lastLive
        let previousRefresh = lastRefresh
        let aliases = state.applicationPaths
        Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) {
                Self.loadRefresh(url: url, previous: previous, previousRefresh: previousRefresh,
                                 applications: applications, aliases: aliases)
            }.value
            guard let self else { return }
            self.refreshInProgress = false
            guard self.refreshGeneration == generation else { return }
            switch outcome {
            case .missing:
                self.live = nil
                self.lastLive = nil
                self.routeRates = [:]
                self.applicationRates = [:]
            case .unchanged:
                break
            case .updated(let current, let routes, let apps, let now):
                self.routeRates = routes
                self.applicationRates = apps
                self.live = current
                self.lastLive = current
                self.lastRefresh = now
                if self.stateIsValid { self.error = nil }
            case .failed(let message):
                self.error = message
            }
        }
    }

    nonisolated private static func loadRefresh(url: URL, previous: TrafficDocument?,
                                                previousRefresh: Date, applications: [RoutedApplication],
                                                aliases: [String: [String]]) -> TrafficRefreshOutcome {
        do {
            guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
            let current = try JSONDecoder().decode(TrafficDocument.self, from: Data(contentsOf: url))
            guard TrafficSnapshot(sources: [current]).valid() else { throw TrafficStatisticsError.invalidData }
            if let previous, previous.id == current.id, previous.updatedAt == current.updatedAt {
                return .unchanged
            }
            let now = Date()
            let seconds = now.timeIntervalSince(previousRefresh)
            guard let previous, previous.id == current.id, seconds > 0 else {
                return .updated(current, [:], [:], now)
            }
            let old = aggregate(previous.entries, applications: applications, aliases: aliases)
            let latest = aggregate(current.entries, applications: applications, aliases: aliases)
            var routes: [String: TrafficBytes] = [:]
            for (route, days) in latest.routes {
                routes[route] = rate(current: days, previous: old.routes[route] ?? [:], seconds: seconds)
            }
            var apps: [UUID: TrafficBytes] = [:]
            for (id, days) in latest.applications {
                apps[id] = rate(current: days, previous: old.applications[id] ?? [:], seconds: seconds)
            }
            return .updated(current, routes, apps, now)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    nonisolated private static func rate(current: [String: TrafficBytes], previous: [String: TrafficBytes],
                             seconds: TimeInterval) -> TrafficBytes {
        let currentTotal = current.values.reduce(TrafficBytes(), +)
        let previousTotal = previous.values.reduce(TrafficBytes(), +)
        let delta = currentTotal.after(previousTotal)
        return TrafficBytes(upload: Int64(Double(delta.upload) / seconds),
                            download: Int64(Double(delta.download) / seconds))
    }

    func archive(applications: [RoutedApplication] = []) throws -> TrafficSnapshot {
        guard stateIsValid else { throw TrafficStatisticsError.invalidData }
        var result = state
        for app in applications {
            let bundle = URL(fileURLWithPath: app.bundlePath).standardizedFileURL
            let executable = URL(fileURLWithPath: app.executablePath).standardizedFileURL
            let current = Array(Set([bundle.path, bundle.resolvingSymlinksInPath().path,
                                     executable.path, executable.resolvingSymlinksInPath().path])).sorted()
            let known = result.applicationPaths[app.id.uuidString] ?? []
            result.applicationPaths[app.id.uuidString] =
                Array(known.filter { !current.contains($0) }.suffix(32 - current.count)) + current
        }
        if FileManager.default.fileExists(atPath: Self.liveURL.path) {
            let current = try JSONDecoder().decode(TrafficDocument.self, from: Data(contentsOf: Self.liveURL))
            guard TrafficSnapshot(sources: [current]).valid() else { throw TrafficStatisticsError.invalidData }
            result.sources.removeAll { $0.id == current.id }
            result.sources.append(current)
            return result
        }
        return result
    }

    func restore(_ archive: TrafficSnapshot) throws {
        guard archive.valid() else { throw TrafficStatisticsError.invalidData }
        var restored = archive
        if FileManager.default.fileExists(atPath: Self.liveURL.path) {
            let current = try JSONDecoder().decode(TrafficDocument.self, from: Data(contentsOf: Self.liveURL))
            restored.sources.removeAll { $0.id == current.id }
        }
        try save(restored)
    }

    func resetRoute(_ route: String, applications: [RoutedApplication]) throws {
        guard stateIsValid else { throw TrafficStatisticsError.invalidData }
        var changed = state
        changed.routeResets[route] = Self.aggregate(allEntries(), applications: applications,
                                                   aliases: state.applicationPaths).routes[route] ?? [:]
        try save(changed)
    }

    func resetApplication(_ app: RoutedApplication, applications: [RoutedApplication]) throws {
        guard stateIsValid else { throw TrafficStatisticsError.invalidData }
        var changed = state
        changed.applicationResets[app.id.uuidString] =
            Self.aggregate(allEntries(), applications: applications,
                           aliases: state.applicationPaths).applications[app.id] ?? [:]
        try save(changed)
    }

    private func save(_ snapshot: TrafficSnapshot) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: Self.stateURL, options: .atomic)
        state = snapshot
        stateIsValid = true
        error = nil
    }

    private func allEntries() -> [TrafficEntry] {
        let archived = state.sources.filter { $0.id != live?.id }.flatMap(\.entries)
        return archived + (live?.entries ?? [])
    }

    func totals(applications: [RoutedApplication], period: TrafficPeriod,
                today: String) -> (routes: [String: TrafficBytes], applications: [UUID: TrafficBytes]) {
        Self.totals(snapshot: state, live: live, applications: applications, period: period, today: today)
    }

    nonisolated static func totals(snapshot: TrafficSnapshot, live: TrafficDocument?, applications: [RoutedApplication],
                       period: TrafficPeriod, today: String) ->
        (routes: [String: TrafficBytes], applications: [UUID: TrafficBytes]) {
        let entries = snapshot.sources.filter { $0.id != live?.id }.flatMap(\.entries) + (live?.entries ?? [])
        let raw = aggregate(entries, applications: applications, aliases: snapshot.applicationPaths)
        func sum(_ days: [String: TrafficBytes], reset: [String: TrafficBytes]) -> TrafficBytes {
            days.filter { period.includes($0.key, today: today) }.reduce(TrafficBytes()) { total, row in
                total + row.value.after(reset[row.key] ?? TrafficBytes())
            }
        }
        var routes: [String: TrafficBytes] = [:]
        for (route, days) in raw.routes {
            routes[route] = sum(days, reset: snapshot.routeResets[route] ?? [:])
        }
        var apps: [UUID: TrafficBytes] = [:]
        for (id, days) in raw.applications {
            apps[id] = sum(days, reset: snapshot.applicationResets[id.uuidString] ?? [:])
        }
        return (routes, apps)
    }

    static func todayString() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }

    static func owner(of entry: TrafficEntry, applications: [RoutedApplication],
                      aliases: [String: [String]] = [:]) -> UUID? {
        owner(of: entry, matchers: ownerMatchers(applications: applications, aliases: aliases))
    }

    nonisolated private static func ownerMatchers(applications: [RoutedApplication],
                                      aliases: [String: [String]]) -> [(id: UUID, paths: [String])] {
        applications.map { app in
            let bundle = URL(fileURLWithPath: app.bundlePath).standardizedFileURL
            let executable = URL(fileURLWithPath: app.executablePath).standardizedFileURL
            return (app.id, Array(Set([bundle.path, bundle.resolvingSymlinksInPath().path,
                                       executable.path, executable.resolvingSymlinksInPath().path]
                                      + (aliases[app.id.uuidString] ?? []))))
        }
    }

    nonisolated private static func owner(of entry: TrafficEntry, matchers: [(id: UUID, paths: [String])],
                              matched: inout [String: UUID], unmatched: inout Set<String>) -> UUID? {
        for path in entry.paths {
            if let cached = matched[path] { return cached }
            if unmatched.contains(path) { continue }
            if let app = matchers.first(where: { matcher in
                matcher.paths.contains(where: { path == $0 || path.hasPrefix($0 + "/") })
            }) {
                matched[path] = app.id
                return app.id
            }
            unmatched.insert(path)
        }
        return nil
    }

    nonisolated private static func owner(of entry: TrafficEntry, matchers: [(id: UUID, paths: [String])]) -> UUID? {
        var matched: [String: UUID] = [:]
        var unmatched: Set<String> = []
        return owner(of: entry, matchers: matchers, matched: &matched, unmatched: &unmatched)
    }

    nonisolated private static func aggregate(_ entries: [TrafficEntry], applications: [RoutedApplication],
                                  aliases: [String: [String]]) ->
        (routes: [String: [String: TrafficBytes]], applications: [UUID: [String: TrafficBytes]]) {
        var routes: [String: [String: TrafficBytes]] = [:]
        var apps: [UUID: [String: TrafficBytes]] = [:]
        let matchers = ownerMatchers(applications: applications, aliases: aliases)
        var matchedPaths: [String: UUID] = [:]
        var unmatchedPaths: Set<String> = []
        for entry in entries {
            var routeDays = routes[entry.route] ?? [:]
            routeDays[entry.day] = (routeDays[entry.day] ?? TrafficBytes()) + entry.bytes
            routes[entry.route] = routeDays
            if let id = owner(of: entry, matchers: matchers,
                              matched: &matchedPaths, unmatched: &unmatchedPaths) {
                var appDays = apps[id] ?? [:]
                appDays[entry.day] = (appDays[entry.day] ?? TrafficBytes()) + entry.bytes
                apps[id] = appDays
            }
        }
        return (routes, apps)
    }
}
