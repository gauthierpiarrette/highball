import Foundation

/// On macOS 27.3 Wine 10 can report a local port of zero for Steam's connection
/// to steamwebhelper. Steam then rejects its own web UI (0x3008, highball#953).
enum SteamLoopback {
    /// With the CLI symlink, Bundle.main points at the link's directory. Look
    /// inside the app the link resolves to, never beside an unbundled CLI.
    static func bundledLibrary(executable: URL?) -> URL? {
        guard let binary = executable?.resolvingSymlinksInPath(),
              binary.path.hasSuffix(".app/Contents/MacOS/Highball") else { return nil }
        return binary.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Frameworks/libhbsteamloopback.dylib")
    }

    /// The server alone needs the workaround. Using Bottle.environment for this
    /// would load it into Steam and every game the client launches as well.
    static func serverEnvironment(_ client: [String: String], program: String, engineID: String,
                                  os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                                  library: URL? = bundledLibrary(executable: Bundle.main.executableURL)) -> [String: String]? {
        guard os.majorVersion == 27, os.minorVersion == 3,
              WineRunner.isSteamExecutable(program),
              EngineManifest.line(of: engineID) == "x64-sikarugir10.0_6",
              client["HB_STEAM_LOOPBACK"] != "0",
              let library, FileManager.default.isReadableFile(atPath: library.path) else { return nil }
        var server = client
        let inserted = (client["DYLD_INSERT_LIBRARIES"] ?? "").split(separator: ":").map(String.init)
        server["DYLD_INSERT_LIBRARIES"] = ([library.path] + inserted.filter { $0 != library.path }).joined(separator: ":")
        return server
    }

    /// Start the same daemon Wine would spawn on a cold launch. Its parent
    /// exits when the server is ready. A pipe would stay open for its lifetime.
    static func startServer(_ binary: URL, environment: [String: String]) -> Bool {
        let server = Process()
        server.executableURL = binary
        server.environment = environment
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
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
