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
