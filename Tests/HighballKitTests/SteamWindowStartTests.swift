import XCTest
@testable import HighballKit

/// Opening Steam's window with no client running stopped the environment so Steam could start
/// with sync off, and the stop ended whatever else ran there, a game started from its own
/// shortcut included (highball#862).
final class SteamWindowStartTests: XCTestCase {
    private var root: URL!
    private var children: [Process] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "hb-window-\(UUID().uuidString)")
        for folder in ["prefix/drive_c/windows/system32", "prefix/drive_c/Program Files (x86)/Steam/bin/cef/cef.win64",
                       "prefix/drive_c/Program Files (x86)/Steam/steamapps/common/Bar", "prefix/drive_c/Games/Foo",
                       "prefix/drive_c/users/me/Downloads", "server"] {
            try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
    }

    override func tearDown() {
        for child in children where child.isRunning {
            child.terminate()
            child.waitUntilExit()
        }
        children = []
        try? FileManager.default.removeItem(at: root)
    }

    private var prefixURL: URL { root.appending(path: "prefix") }
    private var serverURL: URL { root.appending(path: "server") }
    /// The prefix and the server directory as the app passes them, in canonical form (`/var`).
    private var prefix: String { ProcessTable.canonical(prefixURL.path) }
    private var server: String { ProcessTable.canonical(serverURL.path) }

    /// A folder of the test as the kernel reports a working directory there, every link resolved
    /// (`/private/var`), the form the canonical server directory is compared against.
    private func reported(_ url: URL) throws -> String {
        let resolved = try XCTUnwrap(Darwin.realpath(url.path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The tests below mean something only where the kernel's form and the canonical one differ,
    /// as the real server directory's do (`/private/tmp` against `/tmp`).
    private func requireLinkedFolder() throws {
        try XCTSkipIf(try reported(serverURL) == server, "the temporary folder sits behind no link here")
    }

    private func process(_ argv0: String, in folder: String) throws -> ProcessFacts {
        ProcessFacts(pid: 1, arguments: [argv0], workingDirectory: try reported(root.appending(path: folder)), isWine: true)
    }

    func testAnIdleEnvironmentStopsSoSteamStartsWithSyncOff() {
        for serverRuns in [true, false] {
            XCTAssertEqual(SteamRestart.windowStart(sync: .msync, idle: true, serverRuns: serverRuns, liveSync: nil), .syncOff(stop: true))
            XCTAssertEqual(SteamRestart.windowStart(sync: .msync, idle: true, serverRuns: serverRuns, liveSync: .msync), .syncOff(stop: true))
            XCTAssertEqual(SteamRestart.windowStart(sync: .esync, idle: true, serverRuns: serverRuns, liveSync: .esync), .syncOff(stop: true))
        }
    }

    func testAProgramRunningKeepsTheServerAndSteamJoinsIt() {
        XCTAssertEqual(SteamRestart.windowStart(sync: .msync, idle: false, serverRuns: true, liveSync: .msync), .joinsRunningProgram)
        XCTAssertEqual(SteamRestart.windowStart(sync: .esync, idle: false, serverRuns: true, liveSync: .esync), .joinsRunningProgram)
        // A server whose environment could not be read may still run with sync, so it is said.
        XCTAssertEqual(SteamRestart.windowStart(sync: .msync, idle: false, serverRuns: true, liveSync: nil), .joinsRunningProgram)
    }

    /// Something found in the environment with no server running (a shell in its folder, a
    /// process left over from a crash) stops nothing, and Steam's start makes a server without sync.
    func testABusyEnvironmentWithoutAServerStartsSteamWithSyncOffAndNoStop() {
        XCTAssertEqual(SteamRestart.windowStart(sync: .msync, idle: false, serverRuns: false, liveSync: nil), .syncOff(stop: false))
        XCTAssertEqual(SteamRestart.windowStart(sync: .esync, idle: false, serverRuns: false, liveSync: nil), .syncOff(stop: false))
    }

    /// A server already without sync (an earlier Steam window started it) gives Steam what it needs.
    func testABusyServerAlreadyWithoutSyncNeedsNoWord() {
        XCTAssertEqual(SteamRestart.windowStart(sync: .msync, idle: false, serverRuns: true, liveSync: SyncMode.none), .asIs)
    }

    func testAnEnvironmentWithoutSyncStartsSteamAsAnyProgram() {
        for idle in [true, false] {
            for serverRuns in [true, false] {
                XCTAssertEqual(SteamRestart.windowStart(sync: SyncMode.none, idle: idle, serverRuns: serverRuns, liveSync: SyncMode.none), .asIs)
                XCTAssertEqual(SteamRestart.windowStart(sync: SyncMode.none, idle: idle, serverRuns: serverRuns, liveSync: nil), .asIs)
            }
        }
    }

    /// A server with nothing but plumbing beside it, given as the kernel reports it, is idle.
    func testAServerAndPlumbingAsTheKernelReportsThemAreIdle() throws {
        try requireLinkedFolder()
        let processes = [try process("/e/engine/bin/wineserver", in: "server"),
                         try process(#"C:\windows\system32\services.exe"#, in: "prefix/drive_c/windows")]
        XCTAssertTrue(SteamRestart.isIdle(apartFromClient: processes, prefix: prefix, serverDirectory: server))
    }

    /// Steam's web helpers outliving a stopped client leave the environment idle, so a window
    /// restarted from D3DMetal still gets sync off.
    func testWhatIsLeftOfASteamClientLeavesTheEnvironmentIdle() throws {
        try requireLinkedFolder()
        let steam = "prefix/drive_c/Program Files (x86)/Steam"
        let processes = [try process("/e/engine/bin/wineserver", in: "server"),
                         try process(#"C:\windows\system32\services.exe"#, in: "prefix/drive_c/windows"),
                         try process(#"C:\Program Files (x86)\Steam\bin\cef\cef.win64\steamwebhelper.exe"#, in: steam + "/bin/cef/cef.win64"),
                         try process(#"C:\Program Files (x86)\Steam\steam.exe"#, in: steam)]
        XCTAssertTrue(SteamRestart.isIdle(apartFromClient: processes, prefix: prefix, serverDirectory: server))
        let canonical = processes.compactMap(\.workingDirectory).map(ProcessTable.canonical)
        XCTAssertFalse(ProcessTable.isIdle(workingDirectories: canonical, prefix: prefix, serverDirectory: server))
    }

    /// A game, from Steam or anywhere else, and an installer keep the environment busy.
    func testAGameOrAnInstallerKeepsTheEnvironmentBusy() throws {
        try requireLinkedFolder()
        let base = [try process("/e/engine/bin/wineserver", in: "server"),
                    try process(#"C:\windows\system32\services.exe"#, in: "prefix/drive_c/windows")]
        for other in [try process(#"C:\Games\Foo\Foo.exe"#, in: "prefix/drive_c/Games/Foo"),
                      try process(#"C:\Program Files (x86)\Steam\steamapps\common\Bar\Bar.exe"#, in: "prefix/drive_c/Program Files (x86)/Steam/steamapps/common/Bar"),
                      try process(#"C:\users\me\Downloads\setup.exe"#, in: "prefix/drive_c/users/me/Downloads")] {
            XCTAssertFalse(SteamRestart.isIdle(apartFromClient: base + [other], prefix: prefix, serverDirectory: server), other.arguments[0])
        }
    }

    // MARK: - The composition the app runs, with processes

    /// A Python child that sleeps in `folder` with WINEPREFIX naming the test's prefix, as every
    /// Wine process of an environment carries it. `extra` follows on its command line.
    private func child(in folder: URL, arguments extra: [String] = []) throws -> pid_t {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { throw XCTSkip("no python3 to stand in for Wine's processes") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", "-c", "import time; time.sleep(60)"] + extra
        process.currentDirectoryURL = folder
        process.environment = ProcessInfo.processInfo.environment.merging(["WINEPREFIX": prefixURL.path]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        children.append(process)
        return process.processIdentifier
    }

    /// Waits up to ten seconds for every child to be seen in the prefix with its working directory.
    private func waitUntilSeen(_ pids: [pid_t]) -> Bool {
        for _ in 0..<100 {
            let seen = ProcessTable.facts(ofPrefix: prefixURL).filter { $0.workingDirectory != nil }.map(\.pid)
            if Set(pids).isSubset(of: seen) { return true }
            usleep(100_000)
        }
        return false
    }

    /// What `WineRunner.isIdleApartFromSteamClient` asks, with working directories as the kernel
    /// reports them. A stand-in server and a waiting `wineserver -w` beside plumbing leave the
    /// environment idle, the case a Steam window meets right after `stopSteam`.
    func testAServerAloneIsIdleInTheCompositionTheAppRuns() throws {
        try requireLinkedFolder()
        let standIns = [try child(in: serverURL), try child(in: serverURL, arguments: ["-w"]),
                        try child(in: prefixURL.appending(path: "drive_c/windows"))]
        XCTAssertTrue(waitUntilSeen(standIns))
        XCTAssertTrue(ProcessTable.facts(ofPrefix: prefixURL).allSatisfy(\.isWine), "the children are found by WINEPREFIX")
        XCTAssertTrue(SteamRestart.isIdleApartFromClient(inPrefix: prefixURL, serverDirectory: serverURL))

        let game = try child(in: prefixURL.appending(path: "drive_c/Games/Foo"))
        XCTAssertTrue(waitUntilSeen([game]))
        XCTAssertFalse(SteamRestart.isIdleApartFromClient(inPrefix: prefixURL, serverDirectory: serverURL))
    }
}
