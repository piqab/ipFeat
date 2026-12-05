import Darwin
import Foundation

package enum ManagedTunnel {
    package static func interfaceName() -> String? {
        let statePath = "/Library/Application Support/ipFeat/tun-interface"
        guard let name = try? String(contentsOfFile: statePath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              name.range(of: #"\Autun[0-9]+\z"#, options: .regularExpression) != nil else { return nil }

        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(first) }

        let tunnelAddress = inet_addr("172.19.0.1")
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = entry.pointee
            guard String(cString: interface.ifa_name) == name,
                  let address = interface.ifa_addr,
                  address.pointee.sa_family == AF_INET else { continue }
            let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            }
            if ipv4 == tunnelAddress { return name }
        }
        return nil
    }
}
