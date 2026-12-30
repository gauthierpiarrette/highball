import Foundation
import XCTest
@testable import HighballKit

final class NativeGameWindowTests: XCTestCase {
    func testWindowModeOnlyReadsTheGameMacDriverKey() {
        let reg = #"""
        [Software\\Wine\\Mac Driver] 1
        "NativeGameWindow"="free"
        [Software\\Wine\\AppDefaults\\Bloody Hell.exe\\Mac Driver] 1
        "NativeGameWindow"="free"
        [Software\\Wine\\AppDefaults\\Other.exe\\Mac Driver] 1
        "NativeGameWindow"="y"
        [Software\\Wine\\AppDefaults\\Reset.exe\\Mac Driver] 1
        "NativeGameWindow"="n"
        """#
        for (file, mode): (String, NativeGameWindow) in [
            ("bloody hell.exe", .freeCursor), ("Other.exe", .native),
            ("Reset.exe", .standard), ("Unconfigured.exe", .standard)
        ] {
            let exe = URL(fileURLWithPath: "/games/" + file)
            XCTAssertEqual(NativeGameWindow.read(userReg: reg, executable: exe), mode)
        }
    }
}

private actor WindowRegistry {
    var values: [String: String] = [:]
    var writes: [String] = []
    func put(_ mode: String, for name: String) { values[name] = mode }
    func command(_ args: [String]) throws -> (Int32, String) {
        let parts = args[1].split(separator: "\\")
        guard parts.count == 6, parts.prefix(4) == ["HKCU", "Software", "Wine", "AppDefaults"][...],
              parts.last == "Mac Driver", args[2] == "/v", args[3] == "NativeGameWindow" else { throw CocoaError(.fileReadUnknown) }
        let name = String(parts[4])
        switch args[0] {
        case "query":
            guard let value = values[name] else { return (1, "") }
            return (0, "HKEY_CURRENT_USER\r\n    NativeGameWindow    REG_SZ    " + value + "\r\n")
        case "add":
            values[name] = args[7]
        case "delete":
            values.removeValue(forKey: name)
        default:
            throw CocoaError(.fileReadUnknown)
        }
        writes.append(name)
        return (0, "")
    }
}

extension NativeGameWindowTests {
    func testDisablingRestoresOnlyValuesStillOwnedByHighball() async throws {
        let prefix = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let registry = WindowRegistry()
        let settings = NativeWindowSettings()
        let command: NativeWindowSettings.Command = { try await registry.command($0) }
        await registry.put("free", for: "manual.exe")
        await registry.put("free", for: "previous.exe")
        try await settings.set(.native, executable: "Previous.exe", prefix: prefix, command: command)
        try await settings.set(.native, executable: "Changed.exe", prefix: prefix, command: command)
        await registry.put("custom", for: "changed.exe")
        try await settings.set(.freeCursor, executable: "New.exe", prefix: prefix, command: command)
        try await settings.set(.native, executable: "New.exe", prefix: prefix, command: command)
        try await settings.clear(prefix: prefix, command: command)
        try await settings.clear(prefix: prefix, command: command)
        let values = await registry.values
        XCTAssertEqual(values, ["manual.exe": "free", "previous.exe": "free", "changed.exe": "custom"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: prefix.path).isEmpty)
    }

    func testRegistryCleanupFailureStillLaunchesAndRetriesOnNextStart() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let prefix = root.appending(path: "prefix")
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let manifestURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "spike/engine-manifest.json")
        var manifest = try EngineManifest.load(from: manifestURL)
        manifest.nativeGameWindow = false
        let engine = InstalledEngine(manifest: manifest, root: root)
        try fm.createDirectory(at: engine.wineBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The first query has unparseable output. On retry reg.exe reports the value is absent.
        let wine = """
        #!/bin/sh
        if [ "$1" = reg ] && [ "$2" = query ] && [ "$5" = NativeGameWindow ]; then
            if [ -f "$WINEPREFIX/queried" ]; then exit 1; fi
            touch "$WINEPREFIX/queried"
            echo 'unexpected registry output'
        elif [ "$1" = Game.exe ]; then
            echo game-started
        fi
        """
        try wine.write(to: engine.wineBinary, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.wineBinary.path)
        let registry = WindowRegistry()
        try await NativeWindowSettings().set(.native, executable: "Game.exe", prefix: prefix) {
            try await registry.command($0)
        }

        let bottle = Bottle(url: prefix, settings: BottleSettings(name: "test", engineID: engine.id))
        let runner = WineRunner(paths: HighballPaths(home: root), engine: engine, bottle: bottle)
        let exe = prefix.appending(path: "Game.exe")
        let ledger = prefix.appending(path: ".highball-native-window-settings.json")
        let original = try Data(contentsOf: ledger)
        let first = try await runner.start(exe, renderer: .wined3d, program: "Game.exe")
        let log = try String(contentsOf: first.log, encoding: .utf8)
        XCTAssertEqual(first.exitStatus, 0)
        XCTAssertTrue(log.contains("Could not clean up native game settings"))
        XCTAssertTrue(log.contains("game-started"))
        XCTAssertEqual(try Data(contentsOf: ledger), original)

        let second = try await runner.start(exe, renderer: .wined3d, program: "Game.exe")
        XCTAssertEqual(second.exitStatus, 0)
        XCTAssertTrue(try String(contentsOf: second.log, encoding: .utf8).contains("game-started"))
        XCTAssertFalse(fm.fileExists(atPath: ledger.path))
    }

    func testLegacyResetDeletesOnlyTheChosenValueAndRepeatedResetSucceeds() async throws {
        let prefix = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: prefix) }
        let registry = WindowRegistry()
        await registry.put("y", for: "legacy.exe")
        await registry.put("n", for: "other.exe")
        let settings = NativeWindowSettings()
        let command: NativeWindowSettings.Command = { try await registry.command($0) }
        try await settings.clear(prefix: prefix, command: command)
        let untouched = await registry.writes
        XCTAssertTrue(untouched.isEmpty)
        try await settings.set(.standard, executable: "Legacy.exe", prefix: prefix, command: command)
        try await settings.set(.standard, executable: "Legacy.exe", prefix: prefix, command: command)
        let final = await registry.values
        XCTAssertEqual(final, ["other.exe": "n"])
    }
}
