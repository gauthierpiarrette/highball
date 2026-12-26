import XCTest
@testable import HighballKit

/// highball#224: one msync warning repeated millions of times made a 1.4 GB log. Repeats are
/// collapsed into a count, and a runaway log stops at a cap and says so.
final class LogFilterTests: XCTestCase {
    func testRepeatedLinesCollapseIntoACount() {
        var f = LogFilter(progressEvery: 1000)
        var out: [String] = []
        out += f.feed("start")
        for _ in 0..<5 { out += f.feed("msync: warn: node memory pool exhausted") }
        out += f.feed("err: something else")
        out += f.finish()
        XCTAssertEqual(out, ["start", "msync: warn: node memory pool exhausted",
                             "# the line above repeated 4 more times", "err: something else"])
    }

    func testALongRunOfRepeatsReportsProgressAndTheRemainderAtTheEnd() {
        var f = LogFilter(progressEvery: 3)
        var out: [String] = []
        for _ in 0..<8 { out += f.feed("x") }
        out += f.finish()
        XCTAssertEqual(out, ["x", "# the line above repeated 3 more times so far",
                             "# the line above repeated 6 more times so far",
                             "# the line above repeated 7 more times"])
    }

    func testTheLogStopsAtTheCapAndSaysSoOnce() {
        var f = LogFilter(capBytes: 20)
        var out: [String] = []
        for i in 0..<10 { out += f.feed("line \(i)") }
        XCTAssertEqual(out.first, "line 0")
        XCTAssertTrue(out.last?.hasPrefix("# log capped at") ?? false)
        XCTAssertEqual(out.filter { $0.hasPrefix("# log capped") }.count, 1)
        XCTAssertTrue(f.feed("more").isEmpty)
    }

    func testDistinctLinesPassThroughUnchanged() {
        var f = LogFilter()
        let lines = ["# gin header", "a", "b", "a", "b"]
        XCTAssertEqual(lines.flatMap { f.feed($0) } + f.finish(), lines)
    }

    func testSharedLogQuotesTheRepeatedLineEvenWhenTheClientWritesInBetween() throws {
        let log = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: log)
        defer { try? FileManager.default.removeItem(at: log) }
        let server = try WineRunner.appendHandle(for: log)
        let client = try WineRunner.appendHandle(for: log)
        defer { try? server.close(); try? client.close() }
        let pipe = Pipe()
        let warning = #"err: L"Z:\\Users\\player\\x.dll" missing from C:\users\player"#
        let quoted = #""err: L\"Z:\\Users\\player\\x.dll\" missing from C:\users\player""#
        try pipe.fileHandleForWriting.write(contentsOf: Data(String(repeating: warning + "\n", count: 4).utf8))
        try pipe.fileHandleForWriting.close()
        var filter = LogFilter(progressEvery: 2)
        filter.drain(pipe.fileHandleForReading, to: server, shared: true, onOutput: { line in
            if line.hasSuffix("so far") { try? client.write(contentsOf: Data("Steam is running\n".utf8)) }
        })
        let lines = try String(contentsOf: log, encoding: .utf8).components(separatedBy: "\n")
        XCTAssertEqual(lines, [warning, "# \(quoted) repeated 2 more times so far",
                               "Steam is running", "# \(quoted) repeated 3 more times", ""])
    }

    func testServerAndClientCountTheSameLogTowardsTheCap() throws {
        let log = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: log)
        defer { try? FileManager.default.removeItem(at: log) }
        func drain(_ text: String) throws {
            let pipe = Pipe()
            let writer = try WineRunner.appendHandle(for: log)
            defer { try? writer.close() }
            try pipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
            try pipe.fileHandleForWriting.close()
            var filter = LogFilter(capBytes: 128)
            filter.drain(pipe.fileHandleForReading, to: writer, shared: true)
        }
        try drain("client line\n")
        try drain("server\n" + String(repeating: "s", count: 120) + "\n")
        try drain("late output\n")
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("client line\nserver\n"))
        XCTAssertEqual(text.components(separatedBy: "# log capped at").count, 2)
        XCTAssertFalse(text.contains("late output"))
    }

    func testClientDrainKeepsRawDiagnosticsAndFiltersTheLiveLogLikeTheFile() throws {
        let log = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: log)
        defer { try? FileManager.default.removeItem(at: log) }
        let pipe = Pipe()
        let writer = try WineRunner.appendHandle(for: log)
        defer { try? writer.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data("start\nerror\nerror\nerror".utf8))
        try pipe.fileHandleForWriting.close()
        var filter = LogFilter()
        var raw: [String] = [], live: [String] = []
        filter.drain(pipe.fileHandleForReading, to: writer, onLine: { raw.append($0) }, onOutput: { live.append($0) })
        XCTAssertEqual(raw, ["start", "error", "error", "error"])
        XCTAssertEqual(live, ["start", "error", "# the line above repeated 2 more times"])
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), live.joined(separator: "\n") + "\n")
    }
}
