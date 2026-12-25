import XCTest
@testable import HighballKit

final class PlayLinkTests: XCTestCase {
    func testPlayLinksStillParseAndRoundTrip() {
        let steam = PlayLink.parse(URL(string: "highball://play/steam/620?t=abc")!)
        XCTAssertEqual(steam, PlayLink.Request(target: .steam(appid: 620), token: "abc"))
        XCTAssertEqual(PlayLink.url(for: .steam(appid: 620), token: "abc").absoluteString, "highball://play/steam/620?t=abc")
        XCTAssertNil(PlayLink.parse(URL(string: "highball://play/steam/0")!))
    }

    /// Issue #53: a Mac app for a launcher opens it through `highball://open/launcher/<id>`.
    func testLauncherLinkParsesAndRoundTrips() {
        let url = PlayLink.url(for: .launcher(id: "steam"), token: "tok")
        XCTAssertEqual(url.absoluteString, "highball://open/launcher/steam?t=tok")
        XCTAssertEqual(PlayLink.parse(url), PlayLink.Request(target: .launcher(id: "steam"), token: "tok"))
        XCTAssertEqual(PlayLink.Target.launcher(id: "epic").libraryID, "launcher:epic")
        XCTAssertNil(PlayLink.parse(URL(string: "highball://open/steam")!))
        XCTAssertNil(PlayLink.parse(URL(string: "highball://open/launcher/../x")!))
        XCTAssertNil(PlayLink.parse(URL(string: "highball://open/launcher/Steam%20Client")!))
    }

    /// A stub must not drag Highball in front of the game it starts (issue #53).
    func testStubOpensTheLinkInTheBackground() {
        let script = MacAppStub.launchScript(url: URL(string: "highball://play/steam/620?t=x")!)
        XCTAssertTrue(script.contains("/usr/bin/open -g 'highball://play/steam/620?t=x'"))
    }

    /// sh hands the stub's link to open exactly as Highball wrote it: an environment's name may
    /// hold `$` and `'`, which a play link keeps unescaped.
    func testStubPassesTheLinkVerbatim() throws {
        let target = PlayLink.Target.pin(bottle: "Cash$$ $(echo x) Tom's", id: UUID())
        let url = PlayLink.url(for: target, token: "tok")
        let script = MacAppStub.launchScript(url: url).replacingOccurrences(of: "exec /usr/bin/open -g ", with: "printf %s ")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", script]
        let out = Pipe(); p.standardOutput = out
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), url.absoluteString)
        XCTAssertEqual(PlayLink.parse(url)?.target, target)
    }

    /// A title is text in the stub's Info.plist: "Mount & Blade II" made a plist macOS rejects.
    func testStubInfoPlistReadsWithMarkupInTheTitle() throws {
        let name = MacAppStub.appName(for: "Mount & Blade <II> \"Bannerlord\"")
        let data = Data(MacAppStub.infoPlist(appName: name, bundleID: "app.highball.stub.x").utf8)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["CFBundleName"] as? String, name)
        XCTAssertEqual(plist["CFBundleDisplayName"] as? String, name)
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "launch")
    }

    func testShortcutsUseChosenFolderWithoutReplacingAnotherApp() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "shortcuts-\(UUID().uuidString)", directoryHint: .isDirectory)
        let other = folder.appending(path: "Portal & Co.app", directoryHint: .isDirectory)
        let marker = other.appending(path: "original")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        try Data("original".utf8).write(to: marker)
        let link = PlayLink.url(for: .steam(appid: 620), token: "local")
        let app = try MacAppStub.write(title: "Portal & Co", libraryID: "steam:620", url: link, cover: nil,
                                       in: folder)
        XCTAssertEqual(app.lastPathComponent, "Portal & Co 2.app")
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "original")
        XCTAssertEqual(MacAppStub.index(in: [folder])["steam:620"]?.app.resolvingSymlinksInPath().path, app.resolvingSymlinksInPath().path)
        let script = try String(contentsOf: app.appending(path: "Contents/MacOS/launch"), encoding: .utf8)
        XCTAssertEqual(script, MacAppStub.launchScript(url: link))
        let plist = try XCTUnwrap(NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist")))
        XCTAssertEqual(plist["CFBundleDisplayName"] as? String, "Portal & Co")

        let nextFolder = folder.appending(path: "New folder", directoryHint: .isDirectory)
        try fm.createDirectory(at: nextFolder, withIntermediateDirectories: false)
        let updated = try MacAppStub.write(title: "Renamed", libraryID: "steam:620", url: link, cover: nil,
                                           in: nextFolder, otherFolders: [folder])
        XCTAssertTrue(MacAppStub.index(in: [nextFolder]).isEmpty)
        XCTAssertEqual(updated.resolvingSymlinksInPath().path, app.resolvingSymlinksInPath().path, "same target uses its existing shortcut")
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "original")
        try Shell.run("/usr/bin/codesign", ["--verify", "--strict", updated.path])
    }

    func testLegacyShortcutRequiresExactTargetEvenWhenBundleIDsCollide() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "legacy-shortcuts-\(UUID().uuidString)", directoryHint: .isDirectory)
        let contents = folder.appending(path: "Same Name.app/Contents")
        try fm.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let first = PlayLink.Target.epic(appName: "Tom's-game")
        let second = PlayLink.Target.epic(appName: "Tom_s_game")
        XCTAssertEqual(MacAppStub.bundleID(for: first.libraryID), MacAppStub.bundleID(for: second.libraryID))
        try MacAppStub.infoPlist(appName: "Same Name", bundleID: MacAppStub.bundleID(for: first.libraryID))
            .write(to: contents.appending(path: "Info.plist"), atomically: true, encoding: .utf8)
        let url = PlayLink.url(for: first, token: "local")
        let scriptURL = contents.appending(path: "MacOS/launch")
        for script in ["#!/bin/sh\nexec /usr/bin/open \"\(url.absoluteString)\"\n",
                       "#!/bin/sh\nexec /usr/bin/open -g \"\(url.absoluteString)\"\n",
                       MacAppStub.launchScript(url: url)] {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            let index = MacAppStub.index(in: [folder])
            let app = try XCTUnwrap(index[first.libraryID]).app
            XCTAssertNil(index[second.libraryID])
            XCTAssertThrowsError(try MacAppStub.remove(libraryID: second.libraryID, at: app))
            XCTAssertTrue(fm.fileExists(atPath: app.path))
        }
    }

    func testRenamedPinUpdatesItsExistingShortcut() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let uuid = UUID()
        let old = PlayLink.Target.pin(bottle: "Old: Gaming", id: uuid)
        let renamed = PlayLink.Target.pin(bottle: "New: Gaming", id: uuid)
        let original = try MacAppStub.write(title: "My Program", libraryID: old.libraryID,
                                            url: PlayLink.url(for: old, token: "local"), cover: nil, in: folder)
        let index = MacAppStub.index(in: [folder], currentPins: [renamed.libraryID])
        let matched = try XCTUnwrap(index[renamed.libraryID])
        XCTAssertEqual(matched.libraryID, old.libraryID)
        XCTAssertEqual(matched.app.standardizedFileURL, original.standardizedFileURL)

        let link = PlayLink.url(for: renamed, token: "local")
        let updated = try MacAppStub.write(title: "My Program", libraryID: renamed.libraryID, url: link,
                                           cover: nil, in: folder, currentPins: [renamed.libraryID])
        XCTAssertEqual(updated.standardizedFileURL, original.standardizedFileURL)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["My Program.app"])
        XCTAssertNil(MacAppStub.index(in: [folder])[old.libraryID])
        XCTAssertEqual(try String(contentsOf: updated.appending(path: "Contents/MacOS/launch"), encoding: .utf8),
                       MacAppStub.launchScript(url: link))
    }

    func testClonedPinsKeepSeparateShortcutsAndAmbiguousRenamesHaveNoMatch() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let uuid = UUID()
        let original = PlayLink.Target.pin(bottle: "Games", id: uuid)
        let copy = PlayLink.Target.pin(bottle: "Games copy", id: uuid)
        let pins: Set<String> = [original.libraryID, copy.libraryID]
        let app = try MacAppStub.write(title: "My Program", libraryID: original.libraryID,
                                       url: PlayLink.url(for: original, token: "local"), cover: nil, in: folder, currentPins: pins)
        XCTAssertNil(MacAppStub.index(in: [folder], currentPins: pins)[copy.libraryID])
        let second = try MacAppStub.write(title: "My Program", libraryID: copy.libraryID,
                                          url: PlayLink.url(for: copy, token: "local"), cover: nil, in: folder, currentPins: pins)
        XCTAssertNotEqual(app.standardizedFileURL, second.standardizedFileURL)
        let later = PlayLink.Target.pin(bottle: "Another name", id: uuid)
        let index = MacAppStub.index(in: [folder], currentPins: [later.libraryID])
        XCTAssertNil(index[later.libraryID])
        XCTAssertEqual(index[original.libraryID]?.app.standardizedFileURL, app.standardizedFileURL)
        XCTAssertEqual(index[copy.libraryID]?.app.standardizedFileURL, second.standardizedFileURL)
    }

    func testFinderRemovalIsQuietAndAReplacementStaysPut() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let app = try MacAppStub.write(title: "Portal", libraryID: "steam:620",
                                       url: PlayLink.url(for: .steam(appid: 620), token: "local"), cover: nil, in: folder)
        let shortcut = try XCTUnwrap(MacAppStub.index(in: [folder])["steam:620"])
        try fm.removeItem(at: app)
        XCTAssertFalse(try MacAppStub.remove(libraryID: shortcut.libraryID, at: shortcut.app))
        XCTAssertFalse(try MacAppStub.remove(libraryID: shortcut.libraryID, at: shortcut.app))
        XCTAssertTrue(MacAppStub.index(in: [folder]).isEmpty)

        try fm.createDirectory(at: app, withIntermediateDirectories: false)
        XCTAssertThrowsError(try MacAppStub.remove(libraryID: shortcut.libraryID, at: shortcut.app))
        XCTAssertTrue(fm.fileExists(atPath: app.path))
    }
}
