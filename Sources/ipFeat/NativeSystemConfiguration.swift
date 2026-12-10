import CryptoKit
import Foundation
import SystemConfiguration

enum NativeSystemConfiguration {
    static func profile(for configuration: RoutingConfiguration, resolver: String, useSystemDNS: Bool = false) throws -> Data {
        let server = try useSystemDNS ? primarySystemResolver() : resolver.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SavedIPRoute.isIPv4(server) else {
            throw invalid("Укажите IPv4-адрес DNS-сервера для системного движка.")
        }
        guard case .outbound(let defaultRoute) = SingBoxConfigurationGenerator.defaultRoute(for: configuration) else {
            throw invalid("Для системного движка нужен исходящий маршрут по умолчанию.")
        }

        let root = try JSONSerialization.jsonObject(with: Data(configuration.mainConfigurationJSON.utf8)) as? [String: Any] ?? [:]
        let sourceRoute = root["route"] as? [String: Any] ?? [:]
        let sourceDNS = root["dns"] as? [String: Any] ?? [:]
        let sourceInbounds = root["inbounds"] as? [[String: Any]] ?? []
        guard Set(root.keys).isSubset(of: ["$schema", "log", "dns", "inbounds", "outbounds", "route"]),
              Set(sourceRoute.keys).isSubset(of: ["rules", "final", "auto_detect_interface", "find_process", "default_domain_resolver"]),
              (sourceRoute["rules"] as? [Any] ?? []).isEmpty,
              Set(sourceDNS.keys).isSubset(of: ["servers", "final", "strategy"]),
              sourceInbounds.allSatisfy({ $0["type"] as? String == "tun" }) else {
            throw invalid("Основная конфигурация содержит собственные правила, параметры DNS или входящие подключения, которые пока поддерживает только sing-box.")
        }
        let outbounds = root["outbounds"] as? [[String: Any]] ?? []
        guard outbounds.contains(where: { $0["tag"] as? String == defaultRoute }) else {
            throw invalid("Маршрут по умолчанию «\(defaultRoute)» отсутствует в основной конфигурации.")
        }
        return try JSONSerialization.data(withJSONObject: [
            "dns": "\(server):53",
            "dns_direct": useSystemDNS,
            "prompt_socket": FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/ipFeat/child-route.sock").path,
            "default_route": defaultRoute,
            "outbounds": outbounds,
            "profile": ["version": 1, "name": "ipFeat", "default_route": "direct", "outbounds": [Any](),
                        "block_ipv6": true]
        ], options: [.sortedKeys])
    }

    private static func primarySystemResolver() throws -> String {
        func entry(_ key: String) -> [String: Any]? {
            SCDynamicStoreCopyValue(nil, key as CFString) as? [String: Any]
        }
        let primary = entry("State:/Network/Global/IPv4")?["PrimaryService"] as? String
        let serviceDNS = primary.map { ["State:/Network/Service/\($0)/DNS", "Setup:/Network/Service/\($0)/DNS"] } ?? []
        for key in serviceDNS + ["State:/Network/Global/DNS"] {
            guard let addresses = entry(key)?["ServerAddresses"] as? [String] else { continue }
            if let address = addresses.first(where: {
                SavedIPRoute.isIPv4($0) && !$0.hasPrefix("127.") && !$0.hasPrefix("169.254.") &&
                    !["0.0.0.0", "255.255.255.255", "172.19.0.0", "172.19.0.1", "172.19.0.2", "172.19.0.3"].contains($0)
            }) { return address }
        }
        throw invalid("У основного подключения macOS нет доступного IPv4-адреса DNS. Укажите адрес вручную.")
    }

    static func installedConfigurationHashes(expectedBase: Data, expectedPolicy: Data) throws -> [String] {
        let path = URL(fileURLWithPath: "/Library/LaunchDaemons/com.ipfeat.network.plist")
        let data = try Data(contentsOf: path)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard let arguments = plist?["ProgramArguments"] as? [String],
              arguments.count == 4, !arguments[3].isEmpty else {
            throw invalid("Для переключения нужна запущенная служба sing-box с поддержкой живых правил.")
        }
        return try zip(arguments[2...3], [expectedBase, expectedPolicy]).map { path, expected in
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            if data != expected {
                let currentJSON = try JSONSerialization.jsonObject(with: data) as? NSDictionary
                let expectedJSON = try JSONSerialization.jsonObject(with: expected) as? NSDictionary
                guard let currentJSON, currentJSON.isEqual(expectedJSON) else {
                    throw invalid("Активная конфигурация отличается от настроек. Сначала примените правила sing-box.")
                }
            }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func invalid(_ message: String) -> RoutingConfigurationError {
        .invalidMainConfiguration(message)
    }
}
