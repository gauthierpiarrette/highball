import XCTest
import Darwin
@testable import HighballKit

final class EpicUpdatesTests: XCTestCase {
    private var root: URL!
    private var store: EpicStore!
    private var install: URL { root.appending(path: "game") }

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { throw XCTSkip("needs python3") }
        root = FileManager.default.temporaryDirectory.appending(path: "epic-updates-\(UUID().uuidString)")
        store = EpicStore(paths: HighballPaths(home: root))
        for dir in [install, store.configDir, store.binary.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Self.legendary.write(to: store.binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.binary.path)
        try records()
        try assets("2")
        let files: [[String: Any]] = [
            ["filename": "game.exe", "file_size": 8192, "install_tags": []],
            ["filename": "data.pak", "file_size": 4096, "install_tags": []],
            ["filename": "german.pak", "file_size": 65536, "install_tags": ["de-DE"]]
        ]
        try JSONSerialization.data(withJSONObject: files).write(to: store.configDir.appending(path: "manifest-files.json"))
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func records(version: String = "1", platform: String = "Windows", path: String? = nil, verify: Bool = false,
                         size: Int64 = 4096, savePath: String? = nil, tags: [String]? = nil) throws {
        var record: [String: Any] = ["app_name": "game", "install_path": path ?? install.path,
                                     "version": version, "platform": platform, "needs_verification": verify, "install_size": size]
        record["save_path"] = savePath
        record["install_tags"] = tags
        try JSONSerialization.data(withJSONObject: ["game": record]).write(to: store.configDir.appending(path: "installed.json"))
    }
    private func assets(_ version: String, platform: String = "Windows", file: String = "assets.json") throws {
        try JSONSerialization.data(withJSONObject: [platform: [["app_name": "game", "build_version": version]]])
            .write(to: store.configDir.appending(path: file))
    }
    private func mode(_ value: String) throws { try value.write(to: root.appending(path: "mode"), atomically: true, encoding: .utf8) }
    private func check(_ platform: String = "Windows") -> EpicUpdateStatus { store.checkForUpdate("game", install: install, platform: platform) }
    private func requests() throws -> [[String]] {
        let file = root.appending(path: "requests.jsonl")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode([String].self, from: Data($0.utf8))
        }
    }

    func testCheckRefreshesAssetsWithoutStartingAnUpdate() throws {
        try assets("1")
        try assets("new-build", file: "server.json")
        XCTAssertEqual(check(), .available(installed: "1", latest: "new-build", canPlayInstalled: true))
        XCTAssertEqual(try requests(), [["list-installed", "--check-updates", "--json"]])
        XCTAssertTrue(store.canPlayInstalled("game", install: install, platform: "Windows"))
    }

    func testCurrentVersionContinuesWithoutAnUpdatePrompt() throws {
        try records(version: "2")
        XCTAssertEqual(check(), .current)
    }

    func testCurrentLinkedInstallationDoesNotAskForRepair() throws {
        let linked = try linkedInstall()
        try records(version: "2")
        XCTAssertTrue(store.canPlayInstalled("game", install: linked, platform: "Windows"))
        XCTAssertEqual(store.checkForUpdate("game", install: linked, platform: "Windows"), .current)
    }

    func testLinkedInstallationCanFinishAnUpdate() throws {
        let linked = try linkedInstall()
        XCTAssertEqual(store.checkForUpdate("game", install: linked, platform: "Windows"),
                       .available(installed: "1", latest: "2", canPlayInstalled: true))
        try store.updateForLaunch("game", install: linked, platform: "Windows")
        XCTAssertTrue(store.canPlayInstalled("game", install: linked, platform: "Windows"))
        XCTAssertEqual(store.checkForUpdate("game", install: linked, platform: "Windows"), .current)
    }

    private func linkedInstall() throws -> URL {
        let target = root.appending(path: "shared-game")
        try FileManager.default.moveItem(at: install, to: target)
        try FileManager.default.createSymbolicLink(at: install, withDestinationURL: target)
        // Play supplies a directory hint; Legendary only stores the path, without a slash.
        return URL(fileURLWithPath: install.path, isDirectory: true)
    }

    func testLoginFailureDoesNotTrustCachedVersionsAndStillAllowsInstalledGame() throws {
        try records(version: "2")
        try mode("offline")
        guard case .unavailable(_, let canPlay) = check() else { return XCTFail("must not report cached assets as current") }
        XCTAssertTrue(canPlay)
    }

    func testMissingPlatformCannotBeMistakenForCurrent() throws {
        try assets("2", platform: "Mac")
        guard case .unavailable(_, let canPlay) = check() else { return XCTFail("Windows needs a Windows asset") }
        XCTAssertTrue(canPlay)
    }

    func testUpdateCompletesAndClearsPendingState() throws {
        try store.updateForLaunch("game", install: install, platform: "Windows")
        XCTAssertEqual(check(), .current)
        XCTAssertTrue(store.canPlayInstalled("game", install: install, platform: "Windows"))
        let update = try XCTUnwrap(requests().first { $0.first == "update" })
        XCTAssertTrue(update.contains("--update-only"))
        XCTAssertTrue(update.contains("--skip-sdl"))
        XCTAssertTrue(update.contains("--skip-dlcs"))
        XCTAssertEqual(update[update.firstIndex(of: "--platform")! + 1], "Windows")
    }

    func testFailureCannotLaunchPartialFilesAndRetryRepairsThem() throws {
        try mode("fail")
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"))
        XCTAssertFalse(store.canPlayInstalled("game", install: install, platform: "Windows"))
        XCTAssertEqual(check(), .available(installed: "1", latest: "2", canPlayInstalled: false))
        try mode("")
        try store.updateForLaunch("game", install: install, platform: "Windows")
        XCTAssertEqual(check(), .current)
        XCTAssertTrue(try requests().last(where: { $0.first == "update" })?.contains("--repair-and-update") == true)
    }

    func testSuccessfulRepairCanReportMissingAndCorruptFilesDuringVerification() throws {
        try records(verify: true)
        try mode("repair-findings")
        try store.updateForLaunch("game", install: install, platform: "Windows")
        XCTAssertEqual(check(), .current)
        XCTAssertTrue(store.canPlayInstalled("game", install: install, platform: "Windows"))
    }

    func testRepairFindingsDoNotHideARealInstallerFailure() throws {
        try records(verify: true)
        try mode("repair-error")
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"))
        XCTAssertFalse(store.canPlayInstalled("game", install: install, platform: "Windows"))
    }

    func testRepairPreservesFullInstallSizeAndSaveLocation() throws {
        let saves = root.appending(path: "saves").path
        try records(version: "2", verify: true, size: 12288, savePath: saves)
        try mode("repair-findings")
        try store.updateForLaunch("game", install: install, platform: "Windows")
        let record = try XCTUnwrap(store.installedGames().first)
        XCTAssertEqual(record.install_size, 7, "Legendary retains its own size accounting")
        XCTAssertEqual(store.fullInstalledSize("game"), 12288)
        XCTAssertEqual(record.save_path, saves)
    }

    func testUpdateRecordsFullSelectedSizeRatherThanPatchPayload() throws {
        try records(size: 4096)
        try store.updateForLaunch("game", install: install, platform: "Windows")
        let record = try XCTUnwrap(store.installedGames().first)
        XCTAssertEqual(record.version, "2")
        XCTAssertEqual(record.install_size, 7, "Highball must not rewrite Legendary's patch-size record")
        XCTAssertEqual(store.fullInstalledSize("game"), 12288, "include unchanged files, exclude unselected language packs")
        XCTAssertEqual(try Data(contentsOf: store.configDir.appending(path: "installed.json")),
                       try Data(contentsOf: root.appending(path: "legendary-installed.json")),
                       "Legendary's complete file must remain byte-for-byte unchanged after the update")
        XCTAssertEqual(EpicStore(paths: HighballPaths(home: root)).fullInstalledSize("game"), 12288,
                       "the display size survives reopening Highball")
    }

    func testCachedSizeCannotFollowAnotherInstallationOrSelection() throws {
        try store.updateForLaunch("game", install: install, platform: "Windows")
        XCTAssertEqual(store.fullInstalledSize("game"), 12288)
        try records(version: "3", tags: [""])
        XCTAssertNil(store.fullInstalledSize("game"))
        try records(version: "2", platform: "Mac", tags: [""])
        XCTAssertNil(store.fullInstalledSize("game"))
        try records(version: "2", path: root.appending(path: "moved-game").path, tags: [""])
        XCTAssertNil(store.fullInstalledSize("game"))
        try records(version: "2", tags: ["", "de-DE"])
        XCTAssertNil(store.fullInstalledSize("game"))
        try records(version: "2", tags: [""])
        XCTAssertEqual(store.fullInstalledSize("game"), 12288)
        try FileManager.default.removeItem(at: store.configDir.appending(path: "installed.json"))
        XCTAssertNil(store.fullInstalledSize("game"))
    }

    func testFailedSizeLookupDoesNotTurnACompletedUpdateIntoARepair() throws {
        try mode("size-error")
        try store.updateForLaunch("game", install: install, platform: "Windows")
        XCTAssertEqual(check(), .current)
        XCTAssertTrue(store.canPlayInstalled("game", install: install, platform: "Windows"))
        XCTAssertNil(store.fullInstalledSize("game"))
    }

    func testFailedSizeCacheWriteDoesNotTurnACompletedUpdateIntoARepair() throws {
        try Data().write(to: root.appending(path: "epic-install-sizes"))
        try store.updateForLaunch("game", install: install, platform: "Windows")
        XCTAssertEqual(check(), .current)
        XCTAssertTrue(store.canPlayInstalled("game", install: install, platform: "Windows"))
        XCTAssertNil(store.fullInstalledSize("game"))
    }

    func testMacLaunchResolvesTheRecordedFolderWithoutALibraryCacheEntry() throws {
        try records(platform: "Mac")
        XCTAssertEqual(try store.macInstallForLaunch("game")?.path, install.path)
        XCTAssertEqual(try store.macLaunchInfo("game").executable.path,
                       root.appending(path: "Fallback.app/Contents/MacOS/game").path)
    }

    func testMacLaunchFallsBackToLegendaryWithoutARecordedFolder() throws {
        try records(platform: "Mac", path: root.appending(path: "old-location").path)
        XCTAssertNil(try store.macInstallForLaunch("game"))
        let info = try store.macLaunchInfo("game", offline: true)
        XCTAssertEqual(info.executable.path, root.appending(path: "Fallback.app/Contents/MacOS/game").path)
        XCTAssertTrue(try XCTUnwrap(requests().last).contains("--offline"))
        try FileManager.default.removeItem(at: store.configDir.appending(path: "installed.json"))
        XCTAssertNil(try store.macInstallForLaunch("game"))
        XCTAssertNoThrow(try store.macLaunchInfo("game"))
    }

    func testMacFallbackCannotBypassVerificationOrAnUnreadableRecord() throws {
        try records(platform: "Mac", path: root.appending(path: "old-location").path, verify: true)
        XCTAssertNil(try store.macInstallForLaunch("game"))
        XCTAssertThrowsError(try store.macLaunchInfo("game"))
        try records(platform: "Windows")
        XCTAssertThrowsError(try store.macLaunchInfo("game"))
        try Data("invalid".utf8).write(to: store.configDir.appending(path: "installed.json"))
        XCTAssertThrowsError(try store.macInstallForLaunch("game"))
        XCTAssertThrowsError(try store.macLaunchInfo("game"))
        XCTAssertTrue(try requests().isEmpty)
    }

    func testMacFallbackCannotBypassAPendingUpdateEvenWithoutARecord() throws {
        try records(platform: "Mac")
        try mode("fail")
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Mac"))
        try FileManager.default.removeItem(at: store.configDir.appending(path: "installed.json"))
        XCTAssertThrowsError(try store.macLaunchInfo("game"))
        XCTAssertFalse(try requests().contains { $0.first == "launch" })
    }

    func testMacFallbackCannotBypassAnUpdateLock() throws {
        try records(platform: "Mac")
        let folder = store.configDir.appending(path: "highball-updates")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.appending(path: "game.json.lock").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { flock(fd, LOCK_UN); close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try store.macLaunchInfo("game"))
        XCTAssertTrue(try requests().isEmpty)
    }

    func testMacLaunchRechecksPendingStateAfterFetchingLaunchParameters() throws {
        try records(platform: "Mac")
        try mode("launch-pending")
        XCTAssertThrowsError(try store.macLaunchInfo("game"))
        XCTAssertEqual(try requests().map { $0.first }, ["launch"])
    }

    func testProgressAndFindingsCannotHideALaterErrorInTheSameChunk() {
        let finding = "\rVerification progress: 10/100\r[cli] ERROR: File is missing: \"file\""
        XCTAssertNil(EpicStore.updateFailure(finding, repairing: true))
        XCTAssertNotNil(EpicStore.updateFailure(finding, repairing: false))
        XCTAssertNotNil(EpicStore.updateFailure(finding + "\r[DLWorker] ERROR: Download failed", repairing: true))
    }

    func testOfflineCheckNeverStartsLegendaryAndKeepsRepairSafety() throws {
        guard case .unavailable(_, true) = store.checkForUpdate("game", install: install, platform: "Windows", online: false) else {
            return XCTFail("offline must allow the intact installed game")
        }
        try records(verify: true)
        guard case .unavailable(_, false) = store.checkForUpdate("game", install: install, platform: "Windows", online: false) else {
            return XCTFail("offline cannot make a partial installation playable")
        }
        XCTAssertTrue(try requests().isEmpty)
    }

    func testHungUpdateCheckTimesOutAndLeavesInstalledGamePlayable() throws {
        try mode("wait-check")
        let start = Date()
        let status = store.checkForUpdate("game", install: install, platform: "Windows", timeout: 0.15)
        guard case .unavailable(let reason, true) = status else { return XCTFail("timeout must offer the intact installed game") }
        XCTAssertTrue(reason.contains("timed out"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertTrue(store.canPlayInstalled("game", install: install, platform: "Windows"))
    }

    func testSkipStopsAnInFlightCheckWithoutStartingAnUpdate() async throws {
        try mode("wait-check")
        let control = LegendaryControl(grace: 0.1)
        defer { control.stop() }
        let store = try XCTUnwrap(store), install = install
        let task = Task.detached { store.checkForUpdate("game", install: install, platform: "Windows", control: control) }
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: root.appending(path: "check-started").path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        control.stop()
        let status = await task.value
        XCTAssertTrue(status.canPlayInstalled)
        XCTAssertFalse(try requests().contains { $0.first == "update" })
    }

    func testZeroExitWithoutUpdatingIsNotSuccess() throws {
        try mode("noop")
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"))
        XCTAssertFalse(store.canPlayInstalled("game", install: install, platform: "Windows"))
    }

    func testRepairCannotClearPendingMarkerWithoutACompletionReceipt() throws {
        try records(version: "2")
        try mode("fail")
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"))
        try mode("noop")
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"))
        XCTAssertFalse(store.canPlayInstalled("game", install: install, platform: "Windows"))
    }

    func testLockRefusalDoesNotMarkUntouchedFilesAsPartial() throws {
        try mode("locked")
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"))
        XCTAssertTrue(store.canPlayInstalled("game", install: install, platform: "Windows"))
    }

    func testAnotherInstallationOrPlatformIsNeverUpdated() throws {
        try records(path: root.appending(path: "another-game").path)
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"))
        XCTAssertTrue(try requests().isEmpty)
        try records(platform: "Mac")
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"))
        XCTAssertTrue(try requests().isEmpty)
    }

    func testMacUpdatesKeepTheirPlatform() throws {
        try records(platform: "Mac")
        try assets("mac-2", platform: "Mac")
        try store.updateForLaunch("game", install: install, platform: "Mac")
        XCTAssertEqual(check("Mac"), .current)
        let args = try XCTUnwrap(requests().first { $0.first == "update" })
        XCTAssertEqual(args[args.firstIndex(of: "--platform")! + 1], "Mac")
    }

    func testStopEndsDownloaderAndKeepsPartialInstallBlocked() async throws {
        try mode("wait")
        let control = LegendaryControl(grace: 0.1)
        defer { control.stop() }
        let store = try XCTUnwrap(store), install = install
        let task = Task.detached { try store.updateForLaunch("game", install: install, platform: "Windows", control: control) }
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: root.appending(path: "started").path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertThrowsError(try store.updateForLaunch("game", install: install, platform: "Windows"), "a second Highball must not replace the first update's marker")
        XCTAssertFalse(store.canPlayInstalled("game", install: install, platform: "Windows"))
        control.stop()
        do { try await task.value; XCTFail("stopped update must not succeed") } catch {}
        XCTAssertFalse(store.canPlayInstalled("game", install: install, platform: "Windows"))
    }

    private static let legendary = #"""
    #!/usr/bin/python3
    import json, os, sys, time, signal
    from pathlib import Path
    home = Path(__file__).parent.parent
    config = Path(os.environ['LEGENDARY_CONFIG_PATH'])
    args = sys.argv[1:]
    with (home / 'requests.jsonl').open('a') as log:
        log.write(json.dumps(args) + '\n')
    mode = (home / 'mode').read_text() if (home / 'mode').exists() else ''
    installed = json.loads((config / 'installed.json').read_text()) if (config / 'installed.json').exists() else {}
    if args[0] == 'list-installed':
        if mode == 'wait-check' and '--check-updates' in args:
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            (home / 'check-started').touch()
            time.sleep(60)
        if mode == 'offline':
            print('[cli] ERROR: Login failed! Not checking for updates.', file=sys.stderr)
        elif (config / 'server.json').exists():
            (config / 'assets.json').write_bytes((config / 'server.json').read_bytes())
        print(json.dumps(list(installed.values())))
    elif args[0] == 'list-files':
        if mode == 'size-error':
            print('size lookup failed', file=sys.stderr)
            sys.exit(1)
        print(Path(args[args.index('--manifest') + 1]).read_text())
    elif args[0] == 'launch':
        if mode == 'launch-pending':
            (config / 'highball-updates').mkdir(exist_ok=True)
            (config / 'highball-updates' / 'game.json').write_text('{}')
        print(json.dumps({'game_directory': str(home), 'game_executable': 'Fallback.app/Contents/MacOS/game'}))
    elif args[0] == 'update':
        if mode == 'locked':
            print('[cli] CRITICAL: Failed to acquire installed data lock, only one instance of Legendary may install/import/move applications at a time.')
            sys.exit(0)
        if mode == 'fail':
            print('[cli] ERROR: Update interrupted after writing files')
            sys.exit(1)
        if mode == 'noop':
            sys.exit(0)
        if mode == 'wait':
            (home / 'started').touch()
            time.sleep(60)
        if mode in ('repair-findings', 'repair-error'):
            assert '--repair' in args
            print('\rVerification progress: 10/100\r[cli] ERROR: File is missing: "game/data/version.txt"', file=sys.stderr)
            print('\rVerification progress: 11/100\r[cli] ERROR: File does not match hash: "game/data/archive.pak"', file=sys.stderr)
            print('[cli] ERROR: Verification failed, 1 file(s) corrupted, 1 file(s) are missing.', file=sys.stderr)
        record = installed[args[1]]
        platform = args[args.index('--platform') + 1]
        record['version'] = json.loads((config / 'assets.json').read_text())[platform][0]['build_version']
        record['needs_verification'] = False
        record['install_size'] = 7
        record['install_tags'] = ['']
        record['save_path'] = args[args.index('--save-path') + 1] if '--save-path' in args else None
        (config / 'manifests').mkdir(exist_ok=True)
        (config / 'manifests' / f'{args[1]}_{platform}_{record["version"]}.manifest').write_bytes((config / 'manifest-files.json').read_bytes())
        (config / 'installed.json').write_text(json.dumps(installed))
        (home / 'legendary-installed.json').write_bytes((config / 'installed.json').read_bytes())
        if mode == 'repair-error':
            print('[cli] CRITICAL: Not enough available disk space!', file=sys.stderr)
        print('[cli] INFO: Finished installation process in 0.01 seconds.', file=sys.stderr)
    else:
        sys.exit(2)
    """#
}
