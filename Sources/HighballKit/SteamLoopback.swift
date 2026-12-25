import Foundation

/// Wine can cache port zero for the connection to steamwebhelper. Steam then
/// rejects its own web UI (0x3008, highball#953). Only wineserver calls connect.
enum SteamLoopback {
    static let libraryName = "libhbsteamloopback.dylib"

    private static func isHelper(_ path: Substring) -> Bool {
        path == libraryName || path.hasSuffix("/" + libraryName)
    }

    static func skipNote(live: [String: String]?) -> String? {
        // If the server exited during the lookup, Wine starts its own without the helper.
        let libraries = (live?["DYLD_INSERT_LIBRARIES"] ?? "").split(separator: ":")
        guard !libraries.contains(where: isHelper) else { return nil }
        return "wineserver is already running, skipped starting it with the Steam loopback fix"
    }

    /// Wine's services inherit the first client's libraries. The server can
    /// have the extra helper even when the next launch is not Steam.
    static func clientLibraries(_ value: String?) -> [Substring] {
        (value ?? "").split(separator: ":").filter { !isHelper($0) }
    }

    static func serverEnvironment(_ client: [String: String], library: URL) -> [String: String] {
        var server = client
        let inserted = clientLibraries(client["DYLD_INSERT_LIBRARIES"])
        server["DYLD_INSERT_LIBRARIES"] = ([library.path] + inserted.map(String.init)).joined(separator: ":")
        return server
    }

    /// Keep draining stderr until the daemon closes it, even if Highball quits first.
    /// Only Highball's own entry points know the filter argument. Other hosts of
    /// HighballKit can drain in process, like the client log.
    private static func drainServer(_ pipe: Pipe, to log: URL) throws {
        let writer = try WineRunner.appendHandle(for: log)
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(),
              ["Highball", "HighballApp", "highball"].contains(executable.lastPathComponent) else {
            let reader = pipe.fileHandleForReading
            DispatchQueue.global(qos: .utility).async {
                var filter = LogFilter()
                filter.drain(reader, to: writer, shared: true)
                try? writer.close()
            }
            return
        }
        defer { try? writer.close() }
        let filter = Process()
        filter.executableURL = executable
        filter.arguments = [LogFilter.serverArgument]
        // Neither the caller's WINEPREFIX nor its working directory should make
        // the log reader look like another running game to ProcessTable.
        filter.environment = [:]
        filter.currentDirectoryURL = URL(fileURLWithPath: "/")
        filter.standardInput = pipe
        filter.standardOutput = writer
        filter.standardError = FileHandle.nullDevice
        try filter.run()
    }

    /// The parent exits when the server is ready. Never wait for stderr EOF here.
    static func startServer(_ binary: URL, environment: [String: String], log: URL) -> Bool {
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
        let errors = Pipe()
        server.standardError = errors
        let exited = DispatchSemaphore(value: 0)
        server.terminationHandler = { _ in exited.signal() }
        do {
            try drainServer(errors, to: log)
            try server.run()
        } catch {
            try? errors.fileHandleForWriting.close()
            return false
        }
        guard exited.wait(timeout: .now() + 5) == .success else {
            if server.isRunning { server.terminate() }
            return false
        }
        return server.terminationStatus == 0
    }
}
