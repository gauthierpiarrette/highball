import XCTest
@testable import HighballKit

/// The backups shared by GOG and Epic syncs (SaveBackups) beyond what GOGSaveSafetyTests covers.
final class SaveBackupsTests: XCTestCase {
    /// A pinned backup (a download's, until it is done or undone) outlives any number of newer
    /// backups of its kind.
    func testAPinnedBackupIsNeverPruned() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "pinned-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let backups = SaveBackups(root: root.appending(path: "backups"))
        let folder = root.appending(path: "saves"), dir = backups.folder("game", install: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("0".utf8).write(to: folder.appending(path: "slot"))
        let pinned = try XCTUnwrap(try backups.backUpLocal(folder, into: dir))
        try SaveBackups.pin(pinned)
        for i in 1...12 {
            try Data("\(i)".utf8).write(to: folder.appending(path: "slot"))
            try backups.backUpLocal(folder, into: dir)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinned.path))
        XCTAssertEqual(backups.backups(in: dir).count, 11, "ten rotating, plus the pinned one")
        SaveBackups.unpin(pinned)
        try Data("13".utf8).write(to: folder.appending(path: "slot"))
        try backups.backUpLocal(folder, into: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinned.path), "pruned like the others once unpinned")
    }
    func testManualSaveCopyKeepsTheGameFilesAndLeavesTheOriginalAlone() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "save-copy-\(UUID().uuidString)", directoryHint: .isDirectory)
        let source = root.appending(path: "prefix/drive_c/users/player/AppData/Roaming/DarkSoulsIII")
        let profile = source.appending(path: "profile", directoryHint: .isDirectory)
        try fm.createDirectory(at: profile, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let slot = profile.appending(path: "DS30000.sl2")
        try Data("first".utf8).write(to: slot)
        let backups = SaveBackups(root: root.appending(path: "backups", directoryHint: .isDirectory))
        let first = try XCTUnwrap(try backups.copyGameSaves(backups.prepareGameSaveCopy(from: source), title: "Dark Souls III"))
        XCTAssertTrue(SaveBackups.isKept(first))
        XCTAssertEqual(try Data(contentsOf: first.appending(path: "profile/DS30000.sl2")), Data("first".utf8))
        try Data("second".utf8).write(to: slot)
        let second = try XCTUnwrap(try backups.copyGameSaves(backups.prepareGameSaveCopy(from: source), title: "Dark Souls III"))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: second.appending(path: "profile/DS30000.sl2")), Data("second".utf8))
        XCTAssertEqual(try Data(contentsOf: slot), Data("second".utf8))
        try fm.createSymbolicLink(at: source.appending(path: "outside"), withDestinationURL: root)
        try fm.createSymbolicLink(at: source.appending(path: "missing"), withDestinationURL: root.appending(path: "absent"))
        let plan = try backups.prepareGameSaveCopy(from: source)
        XCTAssertEqual(plan.bytes, 6)
        XCTAssertEqual(plan.skippedLinks, 2)
        XCTAssertTrue(plan.needsConfirmation)
        let third = try XCTUnwrap(try backups.copyGameSaves(plan, title: "Dark Souls III"))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: third.path), ["profile"])
        XCTAssertEqual(try Data(contentsOf: third.appending(path: "profile/DS30000.sl2")), Data("second".utf8))

        // The size dialog may stay open while a selected file changes.
        try fm.removeItem(at: slot)
        try fm.createSymbolicLink(at: slot, withDestinationURL: first.appending(path: "profile/DS30000.sl2"))
        XCTAssertThrowsError(try backups.copyGameSaves(plan, title: "Dark Souls III"))
        XCTAssertEqual(backups.backups(in: first.deletingLastPathComponent()).count, 3)
        XCTAssertThrowsError(try backups.prepareGameSaveCopy(from: root))
    }

    func testDirectoryAliasKeepsSavesUnderTheirOriginalPath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appending(path: "saves")
        let real = source.appending(path: "profiles")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("slot".utf8).write(to: real.appending(path: "slot"))
        try fm.createSymbolicLink(at: source.appending(path: "alias"), withDestinationURL: real)
        let backups = SaveBackups(root: root.appending(path: "backups"))
        let plan = try backups.prepareGameSaveCopy(from: source)
        XCTAssertEqual(plan.skippedLinks, 1)
        XCTAssertEqual(plan.bytes, 4)
        let copy = try XCTUnwrap(try backups.copyGameSaves(plan, title: "Game"))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: copy.path), ["profiles"])
        XCTAssertEqual(try Data(contentsOf: copy.appending(path: "profiles/slot")), Data("slot".utf8))
        XCTAssertThrowsError(try backups.prepareGameSaveCopy(from: root)) {
            XCTAssertEqual(String(describing: $0), L10n.translate("This folder contains Highball’s save copies. Choose the game’s save folder."))
        }
    }

    func testCancelledManualCopyLeavesNoBackup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appending(path: "saves")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("slot".utf8).write(to: source.appending(path: "slot"))
        let backups = SaveBackups(root: root.appending(path: "backups"))
        let plan = try backups.prepareGameSaveCopy(from: source)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try backups.copyGameSaves(plan, title: "Game")
        }
        do {
            _ = try await task.value
            XCTFail("The cancelled copy finished")
        } catch is CancellationError {}
        let contents = fm.enumerator(atPath: backups.root.path)?.allObjects as? [String] ?? []
        XCTAssertFalse(contents.contains { $0.contains("-mac") || $0.hasSuffix(".partial") })
    }

    func testLargeManualCopyRequiresConfirmationBeforeWritingAnything() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appending(path: "saves")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let slot = source.appending(path: "slot")
        try Data().write(to: slot)
        let handle = try FileHandle(forWritingTo: slot)
        defer { try? handle.close() }
        let backups = SaveBackups(root: root.appending(path: "backups"))
        try handle.truncate(atOffset: 999_999_999)
        XCTAssertFalse(try backups.prepareGameSaveCopy(from: source).needsConfirmation)
        try handle.truncate(atOffset: 1_000_000_000)
        let plan = try backups.prepareGameSaveCopy(from: source)
        XCTAssertEqual(plan.bytes, 1_000_000_000)
        XCTAssertTrue(plan.needsConfirmation)
        XCTAssertFalse(fm.fileExists(atPath: backups.root.path))
    }
}
