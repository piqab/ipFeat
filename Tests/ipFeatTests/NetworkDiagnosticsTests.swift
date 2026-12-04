import Foundation
import XCTest
@testable import ipFeat

final class NetworkDiagnosticsTests: XCTestCase {
    func testReadsAppendAndEarlierWithoutOverlappingLines() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let lines = (0..<4_000).map { "INFO [\($0) 0ms] route for " + String(repeating: "x", count: 77) }
        try Data((lines.joined(separator: "\n") + "\npartial").utf8).write(to: url)
        let latest = try NetworkLogReader.read(url: url, previous: nil, direction: .latest)
        XCTAssertEqual(latest.entries.last?.text, lines.last)
        XCTAssertNotEqual(latest.position.start, 0)

        let oldest = try NetworkLogReader.read(url: url, previous: latest.position, direction: .oldest)
        XCTAssertTrue(oldest.reset)
        XCTAssertEqual(oldest.position.start, 0)
        XCTAssertEqual(oldest.entries.first?.text, lines.first)
        XCTAssertLessThan(oldest.position.end, latest.position.end)

        let earlier = try NetworkLogReader.read(url: url, previous: latest.position, direction: .earlier)
        XCTAssertEqual(earlier.position.end, latest.position.start)
        let first = try NetworkLogReader.read(url: url, previous: earlier.position, direction: .earlier)
        XCTAssertEqual((first.entries + earlier.entries + latest.entries).map(\.text), lines)

        let append = try FileHandle(forWritingTo: url)
        defer { try? append.close() }
        try append.seekToEnd()
        try append.write(contentsOf: Data(" record\n\u{001b}[31mERROR\u{001b}[0m [77 5ms] failed\n".utf8))
        let newer = try NetworkLogReader.read(url: url, previous: latest.position, direction: .newer)
        XCTAssertEqual(newer.entries.map(\.text), ["partial record", "ERROR [77 5ms] failed"])
        XCTAssertEqual(newer.entries.last?.connectionID, "77")
        XCTAssertTrue(NetworkLogCategory.error.matches(newer.entries.last?.text ?? ""))

        try Data("INFO after rotation\n".utf8).write(to: url, options: .atomic)
        let rotated = try NetworkLogReader.read(url: url, previous: newer.position, direction: .newer)
        XCTAssertTrue(rotated.reset)
        XCTAssertEqual(rotated.entries.last?.text, "INFO after rotation")
    }
}
