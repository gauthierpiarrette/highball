import Foundation

/// Stops in flight, by environment. `WineRunner.kill()` waits up to ten seconds on the old
/// wineserver and then ends whatever still runs in the prefix, so a program started meanwhile was
/// ended along with it (status 15 after 0 s, which Play read as the graphics mode failing and
/// offered DXVK for), or joined a server on its way out and hung with one line in its log. Play
/// pressed right after Stop did both (highball#862, Against the Storm). Launches into a prefix wait
/// for its stop to finish first. In this process only: a stop from the command line is not seen.
public enum PrefixStops {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var counts: [String: Int] = [:]
    }
    private static let state = State()

    static func key(_ prefix: URL) -> String { prefix.standardizedFileURL.path }

    static func begin(_ prefix: URL) {
        state.lock.lock(); defer { state.lock.unlock() }
        state.counts[key(prefix), default: 0] += 1
    }

    static func end(_ prefix: URL) {
        state.lock.lock(); defer { state.lock.unlock() }
        let k = key(prefix)
        if let n = state.counts[k], n > 1 { state.counts[k] = n - 1 } else { state.counts[k] = nil }
    }

    public static func isStopping(_ prefix: URL) -> Bool {
        state.lock.lock(); defer { state.lock.unlock() }
        return state.counts[key(prefix)] != nil
    }

    /// Returns once no stop runs in the prefix, or after `limit` seconds. A stop is bounded by its
    /// own ten second wait on the server and the two second grace it gives leftovers.
    public static func waitUntilStopped(_ prefix: URL, limit: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(limit)
        while isStopping(prefix), Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
