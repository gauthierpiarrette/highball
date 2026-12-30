import XCTest
@testable import HighballKit

/// A waiting `wineserver -w` or `wineserver -k` works in the server directory too, and the kernel
/// lists it before the server, so the first process found there was the helper and its environment
/// was read as the server's (highball#862). The server is the holder of the lock in that directory.
final class ProcessTableLiveServerTests: XCTestCase {
    private var folder: URL!
    private var children: [Process] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "hb-server-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for child in children where child.isRunning {
            child.terminate()
            child.waitUntilExit()
        }
        children = []
        try? FileManager.default.removeItem(at: folder)
    }

    /// The server directory in canonical form, as `liveServer(forPrefix:)` passes it.
    private var server: String { ProcessTable.canonical(folder.path) }

    /// A Python child working in the folder, running `code` with `extra` after it on its command line.
    private func child(_ code: String, arguments extra: [String] = []) throws -> pid_t {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { throw XCTSkip("no python3 to stand in for wineserver") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", "-c", code] + extra
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        children.append(process)
        return process.processIdentifier
    }

    private let sleeps = "import time; time.sleep(60)"

    /// Waits up to ten seconds for `condition`.
    private func wait(_ condition: () -> Bool) -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            usleep(100_000)
        }
        return condition()
    }

    func testTheLockHolderIsTheServerWhateverElseWorksInItsDirectory() throws {
        // Wine's server locks the first byte of `lock` for writing and keeps it (acquire_lock).
        let holder = try child("import fcntl, time; f = open('lock', 'a'); fcntl.lockf(f, fcntl.LOCK_EX, 1, 0); time.sleep(60)")
        XCTAssertTrue(wait { ProcessTable.serverLockOwner(inServerDirectory: server) == holder })
        // Started after the holder, so the kernel lists it first, as it listed `wineserver -w`
        // before the server. Its command line has no helper switch, so only the lock tells them apart.
        let newer = try child(sleeps)
        XCTAssertTrue(wait { ProcessTable.workingDirectory(of: newer).map(ProcessTable.canonical) == server })
        XCTAssertEqual(ProcessTable.liveServer(inServerDirectory: server), holder)

        let process = try XCTUnwrap(children.first)
        process.terminate()
        process.waitUntilExit()
        XCTAssertNil(ProcessTable.serverLockOwner(inServerDirectory: server), "a released lock names nobody")
    }

    /// With nobody holding the lock the working directory decides, and the helpers are left out.
    func testWithoutALockHolderTheWorkingDirectoryDecidesWithoutTheHelpers() throws {
        FileManager.default.createFile(atPath: folder.appending(path: "lock").path, contents: nil)
        let plain = try child(sleeps)
        let helpers = [try child(sleeps, arguments: ["-w"]), try child(sleeps, arguments: ["-k9"])]
        XCTAssertTrue(wait {
            ([plain] + helpers).allSatisfy { ProcessTable.workingDirectory(of: $0).map(ProcessTable.canonical) == server }
        })
        XCTAssertNil(ProcessTable.serverLockOwner(inServerDirectory: server))
        XCTAssertEqual(ProcessTable.liveServer(inServerDirectory: server), plain)
    }

    func testAnEmptyOrMissingDirectoryHasNoServer() {
        XCTAssertNil(ProcessTable.liveServer(inServerDirectory: server))
        XCTAssertNil(ProcessTable.serverLockOwner(inServerDirectory: server + "/missing"))
    }

    func testHelperSwitchesAsWineReadsThem() {
        let wineserver = "/e/engine/bin/wineserver"
        for helper in [["-k"], ["-k9"], ["-k", "15"], ["--kill"], ["--kill=9"], ["--ki"], ["-w"], ["--wait"], ["--w"], ["-p", "-w"], ["-fk"], ["-fw"], ["-vk9"]] {
            XCTAssertTrue(ProcessTable.isServerHelper(arguments: [wineserver] + helper), helper.joined(separator: " "))
        }
        for server in [[], ["-p"], ["-p0"], ["--persistent"], ["-d1"], ["--debug=2"], ["-f"], ["--foreground"], ["--"], ["-"], ["-dk"], ["-pw"], ["-fp"]] {
            XCTAssertFalse(ProcessTable.isServerHelper(arguments: [wineserver] + server), server.joined(separator: " "))
        }
    }
}
