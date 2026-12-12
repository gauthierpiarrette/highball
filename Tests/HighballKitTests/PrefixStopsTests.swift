import XCTest
@testable import HighballKit

/// A launch into an environment waits for a stop still running there: Play pressed right after
/// Stop was ended by that stop's sweep of leftovers, or hung on the server going away (highball#862).
final class PrefixStopsTests: XCTestCase {
    func testALaunchWaitsForTheStopAndOnlyInItsOwnEnvironment() async throws {
        let prefix = URL(fileURLWithPath: "/tmp/hb-prefixstops-\(UUID().uuidString)/bottles/Games")
        let other = prefix.deletingLastPathComponent().appending(path: "Other")
        XCTAssertFalse(PrefixStops.isStopping(prefix))
        PrefixStops.begin(prefix)
        PrefixStops.begin(prefix)   // two stops at once, the second ending last
        XCTAssertTrue(PrefixStops.isStopping(prefix))
        XCTAssertTrue(PrefixStops.isStopping(URL(fileURLWithPath: prefix.path + "/")), "the same folder however it's spelled")
        XCTAssertFalse(PrefixStops.isStopping(other), "another environment starts at once")

        let started = Date()
        Task.detached {
            try? await Task.sleep(nanoseconds: 300_000_000)
            PrefixStops.end(prefix)
            try? await Task.sleep(nanoseconds: 300_000_000)
            PrefixStops.end(prefix)
        }
        await PrefixStops.waitUntilStopped(prefix)
        let waited = Date().timeIntervalSince(started)
        XCTAssertFalse(PrefixStops.isStopping(prefix))
        XCTAssertGreaterThanOrEqual(waited, 0.55, "it waited for both stops")
        XCTAssertLessThan(waited, 5)
    }

    func testAStopThatNeverEndsDoesNotHoldALaunchForever() async {
        let prefix = URL(fileURLWithPath: "/tmp/hb-prefixstops-\(UUID().uuidString)/bottles/Stuck")
        PrefixStops.begin(prefix)
        defer { PrefixStops.end(prefix) }
        let started = Date()
        await PrefixStops.waitUntilStopped(prefix, limit: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }
}
