import Foundation
import XCTest
@testable import HighballKit

final class SteamGameIdentityTests: XCTestCase {
    let fm = FileManager.default
    let prefix = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var root: URL { prefix.appending(path: "highball-identities") }
    var unix: URL { prefix.appending(path: "engine") }

    override func setUpWithError() throws {
        try fm.createDirectory(at: unix, withIntermediateDirectories: true)
        let wine = unix.appending(path: "wine")
        try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")).write(to: wine)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wine.path)
        try Data().write(to: unix.appending(path: "ntdll.so"))
    }

    override func tearDownWithError() throws { try fm.removeItem(at: prefix) }

    func testSignedBundleRenameAndCapabilityCleanupPreserveOtherFiles() async throws {
        let identity = SteamGameIdentity()
        let paths = ["/tmp/Game.exe"]
        try await identity.publish(appid: 42, name: "Old", paths: paths, root: root, unix: unix)
        let container = root.appending(path: "steam-42")
        let old = container.appending(path: "Old.app")
        let next = container.appending(path: "New.app")
        let map = root.appending(path: "steam-42.paths")
        let other = container.appending(path: "Someone Else.app")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        try await identity.publish(appid: 42, name: "New", paths: paths, root: root, unix: unix)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertEqual(try String(contentsOf: map, encoding: .utf8), "New.app\n/tmp/Game.exe\n")
        let data = try Data(contentsOf: next.appending(path: "Contents/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["LSUIElement"] as? Bool, true)
        try Shell.run("/usr/bin/codesign", ["--verify", next.path])
        let wine = next.appending(path: "Contents/MacOS/wine")
        let original = try fm.attributesOfItem(atPath: wine.path)[.systemFileNumber] as? NSNumber
        try await identity.publish(appid: 42, name: "New", paths: paths, root: root, unix: unix)
        XCTAssertEqual(try fm.attributesOfItem(atPath: wine.path)[.systemFileNumber] as? NSNumber, original)
        try await identity.clear(in: prefix)
        XCTAssertFalse(fm.fileExists(atPath: next.path))
        XCTAssertFalse(fm.fileExists(atPath: map.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
    }

    func testIdenticalOrphanMapCanRebuildItsBundleButOtherContentsSurvive() async throws {
        let identity = SteamGameIdentity()
        let paths = ["/tmp/Game.exe"]
        let container = root.appending(path: "steam-42")
        let map = root.appending(path: "steam-42.paths")
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        try "My notes\n".write(to: map, atomically: true, encoding: .utf8)
        do {
            try await identity.publish(appid: 42, name: "Game", paths: paths, root: root, unix: unix)
            XCTFail("An unrelated file must stay put")
        } catch { }
        XCTAssertEqual(try String(contentsOf: map, encoding: .utf8), "My notes\n")

        try "Game.app\n/tmp/Game.exe\n".write(to: map, atomically: true, encoding: .utf8)
        let inode = try fm.attributesOfItem(atPath: map.path)[.systemFileNumber] as? NSNumber
        try await identity.publish(appid: 42, name: "Game", paths: paths, root: root, unix: unix)
        try Shell.run("/usr/bin/codesign", ["--verify", container.appending(path: "Game.app").path])
        XCTAssertEqual(try fm.attributesOfItem(atPath: map.path)[.systemFileNumber] as? NSNumber, inode)
    }

    func testLegacyUnsignedBundleAndMapAreCleanedButLinksAreNotFollowed() async throws {
        let identity = SteamGameIdentity()
        let contents = root.appending(path: "steam-12/Legacy.app/Contents")
        let macOS = contents.appending(path: "MacOS")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try Data().write(to: macOS.appending(path: "wine"))
        try fm.createSymbolicLink(at: macOS.appending(path: "ntdll.so"), withDestinationURL: unix.appending(path: "ntdll.so"))
        let info = ["CFBundleIdentifier": "app.highball.game.steam.12", "CFBundlePackageType": "APPL", "CFBundleExecutable": "wine"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        let map = root.appending(path: "steam-12.paths")
        try "Legacy.app\n/tmp/Legacy.exe\n".write(to: map, atomically: true, encoding: .utf8)
        let link = root.appending(path: "steam-13")
        try fm.createSymbolicLink(at: link, withDestinationURL: unix)
        do {
            try await identity.publish(appid: 13, name: "Blocked", paths: ["/tmp/Blocked.exe"], root: root, unix: unix)
            XCTFail("Publishing through a linked folder must fail")
        } catch { }
        try await identity.clear(in: prefix)
        XCTAssertFalse(fm.fileExists(atPath: contents.path))
        XCTAssertFalse(fm.fileExists(atPath: map.path))
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: unix.path)), ["wine", "ntdll.so"])
    }

    func testCleanupKeepsUnreadableLibrariesAndWaitsForManifestRemoval() async throws {
        let identity = SteamGameIdentity()
        let bottle = Bottle(url: prefix, settings: BottleSettings(name: "Fixture", engineID: "test"))
        let steam = bottle.driveC.appending(path: "Program Files (x86)/Steam")
        let steamapps = steam.appending(path: "steamapps")
        let exe = steamapps.appending(path: "common/Here/Game.exe")
        try fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: steam.appending(path: "steam.exe"))
        let manifest = steamapps.appending(path: "appmanifest_42.acf")
        try Data().write(to: manifest)
        try await identity.publish(appid: 42, name: "Here", paths: [exe.resolvingSymlinksInPath().path], root: root, unix: unix)
        try await identity.publish(appid: 43, name: "Offline", paths: ["/Volumes/Absent/steamapps/common/Other/Game.exe"], root: root, unix: unix)
        let map = root.appending(path: "steam-42.paths")
        try await identity.pruneUninstalled(in: bottle, installed: [])
        XCTAssertTrue(fm.fileExists(atPath: map.path))
        try fm.removeItem(at: manifest)
        try await identity.pruneUninstalled(in: bottle, installed: [])
        XCTAssertFalse(fm.fileExists(atPath: map.path))
        XCTAssertTrue(fm.fileExists(atPath: root.appending(path: "steam-43.paths").path))
    }
}
