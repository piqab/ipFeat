import SwiftUI

struct NativeServerInstallView: View {
    @ObservedObject var store: RoutingStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""
    @State private var sshPort = "22"
    @State private var port = "8443"
    @State private var protocolName = "shadowsocks"
    @State private var fingerprint = ""
    @State private var password = ""
    @State private var isInstalling = false
    @State private var message = ""
    @State private var pending: NativeServerResult?

    private let protocols = [
        ("shadowsocks", "Shadowsocks 2022"), ("vless", "VLESS"), ("vmess", "VMess"),
        ("trojan", "Trojan"), ("hysteria2", "Hysteria2"), ("anytls", "AnyTLS")
    ]

    private var available: Bool {
        guard let ssh = Int(sshPort), let service = Int(port) else { return false }
        return (1...65535).contains(ssh) && (1...65535).contains(service) &&
            (protocolName == "hysteria2" || ssh != service) && !host.isEmpty &&
            fingerprint.hasPrefix("SHA256:") && !password.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Новый сервер ipFeat").font(.title2)
            Form {
                TextField("Название маршрута", text: $name)
                TextField("IPv4 сервера", text: $host)
                Picker("Протокол", selection: $protocolName) {
                    ForEach(protocols, id: \.0) { item in
                        Text(item.1).tag(item.0)
                    }
                }
                TextField("Порт протокола", text: $port)
                TextField("Порт SSH", text: $sshPort)
                TextField("Отпечаток SSH SHA256", text: $fingerprint)
                SecureField("Пароль root", text: $password)
            }
            .disabled(isInstalling || pending != nil)
            Text("Debian или Ubuntu с systemd. Сверьте отпечаток SSH до подключения.")
                .font(.caption).foregroundStyle(.secondary)
            if !message.isEmpty { Text(message).textSelection(.enabled) }
            HStack {
                Button("Закрыть") { dismiss() }.disabled(isInstalling)
                Spacer()
                Button(pending == nil ? "Установить и добавить маршрут" : "Сохранить маршрут") {
                    Task { await install() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isInstalling || (pending == nil && !available))
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled(isInstalling)
    }

    private func install() async {
        isInstalling = true
        defer { isInstalling = false }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        message = ""
        do {
            let result: NativeServerResult
            if let pending {
                result = pending
            } else {
                guard let ssh = Int(sshPort), let service = Int(port) else { return }
                let request = NativeServerRequest(host: address, ssh_port: ssh, service_port: service,
                                                  fingerprint: fingerprint.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  password: password, protocol: protocolName)
                password = ""
                message = "Установка ipfeat-server…"
                result = try await Task.detached(priority: .userInitiated) {
                    try NativeServerResult.deploy(request)
                }.value
                pending = result
            }
            var connection = ClientConnection(
                name: title.isEmpty ? "\(result.type) · \(address):\(port)" : title,
                outboundTag: result.tag, serverIPv4: address, protocolName: result.type, singBoxVersion: ""
            )
            connection.nativeServerInstance = result.instance
            connection.serverArchitecture = result.arch
            connection.serverSSHPort = Int(sshPort)
            connection.installationVerified = true
            connection.installationCheckedAt = Date()
            try store.registerClientConnection(connection, outboundJSON: result.outbound,
                                               serverConfiguration: result.metadata)
            pending = nil
            dismiss()
        } catch {
            let label = pending == nil ? "Установка не завершилась" : "Сервер установлен. Маршрут не удалось сохранить"
            message = "\(label). \(error.localizedDescription)"
        }
    }
}

private struct NativeServerRequest: Encodable, Sendable {
    let host: String
    let ssh_port: Int
    let service_port: Int
    let fingerprint: String
    let password: String
    let `protocol`: String
}

private struct NativeServerResult: Sendable {
    let instance: String
    let arch: String
    let type: String
    let tag: String
    let outbound: String
    let metadata: String

    static func deploy(_ request: NativeServerRequest) throws -> Self {
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "ipfeat-deploy"),
              let resources = Bundle.main.resourceURL else {
            throw failure("В этой сборке отсутствует установщик ipfeat-server")
        }
        let process = Process()
        process.executableURL = helper
        process.arguments = [resources.appendingPathComponent("ipfeat-server").path]
        let input = Pipe(), output = Pipe(), diagnostics = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        let data = try JSONEncoder().encode(request)
        try process.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
        } catch {
            try? input.fileHandleForWriting.close()
            process.terminate()
            throw error
        }
        let response = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = diagnostics.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw failure(String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let object = try JSONSerialization.jsonObject(with: response) as? [String: Any],
              let instance = object["instance"] as? String, let arch = object["arch"] as? String,
              let outbound = object["outbound"] as? [String: Any],
              let type = outbound["type"] as? String, let tag = outbound["tag"] as? String else {
            throw failure("Установщик вернул неподдерживаемый ответ")
        }
        let routeJSON = try JSONSerialization.data(withJSONObject: outbound, options: [.sortedKeys])
        let metaJSON = try JSONSerialization.data(withJSONObject: ["ipfeat_server_instance": instance, "architecture": arch])
        return Self(instance: instance, arch: arch, type: type, tag: tag,
                    outbound: String(decoding: routeJSON, as: UTF8.self), metadata: String(decoding: metaJSON, as: UTF8.self))
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "ipFeat.NativeServerDeployment", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
