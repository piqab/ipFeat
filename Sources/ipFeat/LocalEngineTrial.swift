import Combine
import Darwin
import Foundation

@MainActor
final class LocalEngineTrial: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var endpoint = ""
    @Published private(set) var errorMessage = ""
    private var process: Process?

    private static let binary = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ipfeat-engine")
    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: binary.path) }

    func start(connection: ClientConnection, configuration: RoutingConfiguration) {
        guard process == nil, Self.isAvailable else { return }
        errorMessage = ""
        do {
            let config = try ClientQRS.androidConfiguration(connection: connection,
                                                           mainJSON: configuration.mainConfigurationJSON,
                                                           domainRules: configuration.domainRules)
            let profile = try ClientQRS.profileData(name: connection.name, config: config)
            let input = Data((try ClientQRS.frames(profileData: profile).joined(separator: "\n") + "\n").utf8)
            try launch(input)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stop() {
        guard let process else { return }
        endpoint = ""
        if process.isRunning { process.terminate() }
    }

    private func launch(_ input: Data) throws {
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        guard fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let runID = UUID()
        currentRunID = runID
        process.executableURL = Self.binary
        process.arguments = ["run", "-qrs", "-quiet", "-listen", "127.0.0.1:0"]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            let endpoint = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard endpoint.hasPrefix("127.0.0.1:"),
                  let port = UInt16(endpoint.dropFirst("127.0.0.1:".count)), port > 0 else { return }
            Task { @MainActor in
                guard self?.currentRunID == runID else { return }
                self?.endpoint = endpoint
            }
        }
        process.terminationHandler = { [weak self] process in
            let message = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let status = process.terminationStatus
            Task { @MainActor in
                guard let self, self.currentRunID == runID else { return }
                self.process = nil
                self.active = false
                self.endpoint = ""
                self.currentRunID = nil
                if status != 0, !message.isEmpty { self.errorMessage = message }
            }
        }
        do {
            try process.run()
        } catch {
            currentRunID = nil
            outputPipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        self.process = process
        active = true
        Task.detached {
            let writer = inputPipe.fileHandleForWriting
            defer { try? writer.close() }
            try? writer.write(contentsOf: input)
        }
    }

    private var currentRunID: UUID?
}
