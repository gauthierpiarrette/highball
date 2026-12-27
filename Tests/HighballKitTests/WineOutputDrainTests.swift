import Foundation
import XCTest
@testable import HighballKit

final class WineOutputDrainTests: XCTestCase {
    func testSplitLinesAndFinalPartialLineReachBothOutputs() {
        let chunks = [Data("start\nrep".utf8), Data("eat\nrepeat\n".utf8),
                      Data("repeat\nerr: import_dll missing".utf8)]
        var input = chunks.makeIterator()
        var output = Data()
        var live: [String] = []
        WineRunner.drainOutput(readChunk: { input.next() ?? Data() },
                               writeChunk: { output.append($0) },
                               importFailures: Collector(), onOutput: { live.append($0) })
        let expected = ["start", "repeat", "# the line above repeated 2 more times",
                        "err: import_dll missing"]
        XCTAssertEqual(live, expected)
        XCTAssertEqual(String(decoding: output, as: UTF8.self), expected.joined(separator: "\n") + "\n")
    }

    func testCapStillDrainsAndCollectsImportFailures() {
        let chunks = [Data("first\nsecond\n".utf8), Data("err: import_dll missing\n".utf8)]
        var input = chunks.makeIterator()
        var reads = 0
        var output = Data()
        var live: [String] = []
        let failures = Collector()
        WineRunner.drainOutput(readChunk: { reads += 1; return input.next() ?? Data() },
                               writeChunk: { output.append($0) },
                               importFailures: failures, onOutput: { live.append($0) },
                               filter: LogFilter(capBytes: 6))
        XCTAssertEqual(reads, 3) // including EOF
        XCTAssertEqual(failures.lines, ["err: import_dll missing"])
        XCTAssertEqual(live.count, 2)
        XCTAssertEqual(live.first, "first")
        XCTAssertTrue(live.last?.hasPrefix("# log capped at") ?? false)
        XCTAssertEqual(String(decoding: output, as: UTF8.self), live.joined(separator: "\n") + "\n")
    }

    func testAutoreleasedObjectsDoNotSurviveTheNextRead() {
        // Model Foundation's autoreleased temporaries without relying on a noisy RSS threshold.
        weak var previous: NSObject?
        var reads = 0
        autoreleasepool {
            WineRunner.drainOutput(readChunk: {
                XCTAssertNil(previous, "Previous read's autoreleased object survived")
                guard reads < 3 else { return Data() }
                reads += 1
                previous = Unmanaged.passRetained(NSObject()).autorelease().takeUnretainedValue()
                XCTAssertNotNil(previous)
                return Data("line\n".utf8)
            }, writeChunk: { _ in }, importFailures: Collector(), onOutput: nil)
            XCTAssertNil(previous)
        }
        XCTAssertEqual(reads, 3)
    }
}
