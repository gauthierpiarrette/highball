import Foundation

/// Wine can cache port zero for the connection to steamwebhelper. Steam then
/// rejects its own web UI (0x3008, highball#953). Only wineserver calls connect.
enum SteamLoopback {
    static let libraryName = "libhbsteamloopback.dylib"

    /// Wine's services inherit the first client's libraries. The server can
    /// have the extra helper even when the next launch is not Steam.
    static func clientLibraries(_ value: String?) -> [Substring] {
        (value ?? "").split(separator: ":").filter { $0 != libraryName && !$0.hasSuffix("/" + libraryName) }
    }

    static func serverEnvironment(_ client: [String: String], library: URL) -> [String: String] {
        var server = client
        let inserted = clientLibraries(client["DYLD_INSERT_LIBRARIES"])
        server["DYLD_INSERT_LIBRARIES"] = ([library.path] + inserted.map(String.init)).joined(separator: ":")
        return server
    }

    /// Start the same daemon Wine would spawn on a cold launch. Its parent
    /// exits when the server is ready. A pipe would stay open for its lifetime.
    static func startServer(_ binary: URL, environment: [String: String], log: FileHandle) -> Bool {
        // Finder launches with a soft limit of 256. Normally Wine's loader
        // raises it before spawning the server, which Steam can take past 256.
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return false }
        if limit.rlim_cur < limit.rlim_max {
            limit.rlim_cur = limit.rlim_max
            guard setrlimit(RLIMIT_NOFILE, &limit) == 0 else { return false }
        }
        let server = Process()
        server.executableURL = binary
        server.environment = environment
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = log
        let exited = DispatchSemaphore(value: 0)
        server.terminationHandler = { _ in exited.signal() }
        do { try server.run() } catch { return false }
        guard exited.wait(timeout: .now() + 5) == .success else {
            if server.isRunning { server.terminate() }
            return false
        }
        return server.terminationStatus == 0
    }
}
