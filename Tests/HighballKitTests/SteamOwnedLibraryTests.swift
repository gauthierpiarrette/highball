import XCTest
@testable import HighballKit

/// The owned Steam library (highball#199): Steam's binary appinfo.vdf, the librarycache folders
/// that name the account's apps, and how owned-only games join the library.
final class SteamOwnedLibraryTests: XCTestCase {

    // MARK: A synthetic appinfo.vdf

    private struct App {
        var appid: UInt32; var name: String; var type: String; var oslist: String = "windows"
        var osextended: String? = nil
        var parent: UInt32? = nil
        /// Launch entries under config.launch, each with its oslist and optional osarch.
        var launch: [(oslist: String, osarch: String?)] = []
        /// Launch entries that name a program, under their own keys: oslist "" for none.
        var programs: [(key: String, oslist: String, executable: String)] = []
    }

    private func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

    /// Builds a v29 file (keys as indexes into a trailing string table) or a v28 one (inline keys).
    private func appinfo(_ apps: [App], v29: Bool = true) -> Data {
        let keys = ["appinfo", "Common", "name", "type", "oslist", "appid", "osextended", "config", "launch", "osarch", "0", "1", "2", "parent",
                    "executable", "Executable", "5", "6", "8", "9", "10"]
        func key(_ k: String) -> [UInt8] { v29 ? le(UInt32(keys.firstIndex(of: k)!)) : Array(k.utf8) + [0] }
        func str(_ k: String, _ v: String) -> [UInt8] { [0x01] + key(k) + Array(v.utf8) + [0] }
        func int(_ k: String, _ v: UInt32) -> [UInt8] { [0x02] + key(k) + le(v) }
        func obj(_ k: String, _ body: [UInt8]) -> [UInt8] { [0x00] + key(k) + body + [0x08] }

        var entries: [UInt8] = []
        for app in apps {
            // Key case varies in Valve's data; the reader must not care.
            var common = str("name", app.name) + str("type", app.type) + str("oslist", app.oslist)
            if let ext = app.osextended { common += str("osextended", ext) }
            if let parent = app.parent { common += int("parent", parent) }
            var info = int("appid", app.appid) + obj("Common", common)
            if !app.launch.isEmpty || !app.programs.isEmpty {
                let entries = app.launch.enumerated().flatMap { i, l in
                    obj(String(i), obj("config", str("oslist", l.oslist) + (l.osarch.map { str("osarch", $0) } ?? [])))
                } + app.programs.enumerated().flatMap { i, p in
                    // Valve's key case varies here too.
                    obj(p.key, (p.oslist.isEmpty ? [] : obj("config", str("oslist", p.oslist))) + str(i % 2 == 0 ? "executable" : "Executable", p.executable))
                }
                info += obj("config", obj("launch", entries))
            }
            let kv = obj("appinfo", info) + [0x08]
            let header = le(UInt32(2)) + le(UInt32(0)) + le(UInt64(0)) + [UInt8](repeating: 0, count: 20)
                + le(UInt32(1)) + [UInt8](repeating: 0, count: 20)
            entries += le(app.appid) + le(UInt32(header.count + kv.count)) + header + kv
        }
        var out = le(v29 ? SteamAppInfo.magic29 : SteamAppInfo.magic28) + le(UInt32(1))
        if v29 {
            let tableOffset = out.count + 8 + entries.count + 4
            out += le(Int64(tableOffset)) + entries + le(UInt32(0))
            out += le(UInt32(keys.count)) + keys.flatMap { Array($0.utf8) + [0] }
        } else {
            out += entries + le(UInt32(0))
        }
        return Data(out)
    }

    private let apps = [
        App(appid: 1145360, name: "Hades", type: "Game", oslist: "windows,macos"),
        App(appid: 570940, name: "DARK SOULS™: REMASTERED", type: "game"),
        App(appid: 1145361, name: "Hades Soundtrack", type: "Music"),
        App(appid: 228980, name: "Steamworks Common Redistributables", type: "Config"),
    ]

    // MARK: appinfo.vdf

    func testReadsV29() throws {
        let parsed = try SteamAppInfo.parse(appinfo(apps))
        XCTAssertEqual(parsed[1145360], SteamAppInfo.App(name: "Hades", type: "Game", oslist: "windows,macos"))
        XCTAssertEqual(parsed[570940]?.name, "DARK SOULS™: REMASTERED")
        XCTAssertEqual(parsed.count, 4)
    }

    /// Steam for Mac's own reading (highball#310, #316): osextended marks a Mac build that runs,
    /// a 64-bit macOS launch entry does too, and a listed Mac build with neither is 32-bit.
    /// Shaped on the real entries (api.steamcmd.net, 2026-10-11).
    func testReadsTheMacBuildSteamForMacSees() throws {
        let parsed = try SteamAppInfo.parse(appinfo([
            App(appid: 234140, name: "Mad Max", type: "game", oslist: "windows,macos,linux", osextended: "macos64",
                launch: [("windows", nil), ("macos", "64")]),
            App(appid: 1091500, name: "Cyberpunk 2077", type: "game", oslist: "windows,macos", osextended: "macosapplesilicon"),
            App(appid: 352400, name: "LEGO Jurassic World", type: "game", oslist: "windows", osextended: "",
                launch: [("windows", nil), ("macos", "64")]),
            App(appid: 115110, name: "Stacking", type: "game", oslist: "windows,macos,linux", launch: [("macos", nil)]),
            App(appid: 570940, name: "DARK SOULS™: REMASTERED", type: "game"),
        ]))
        XCTAssertEqual(parsed[234140]?.osextended, "macos64")
        XCTAssertEqual(parsed[234140]?.macLaunchArchs, ["64"])
        XCTAssertEqual(parsed[115110]?.macLaunchArchs, [""], "a macOS launch entry naming no osarch")
        XCTAssertEqual(parsed[234140]?.macBuild, .runnable)
        XCTAssertEqual(parsed[1091500]?.macBuild, .runnable, "an Apple Silicon build carries no macos64 mark")
        XCTAssertEqual(parsed[352400]?.macBuild, .runnable, "oslist says Windows, the launch entry says a 64-bit Mac build")
        XCTAssertEqual(parsed[115110]?.macBuild, .only32Bit)
        XCTAssertEqual(parsed[570940]?.macBuild, .absent)

        let root = try steamRoot(owned: [115110, 352400, 570940], appinfo: appinfo([
            App(appid: 352400, name: "LEGO Jurassic World", type: "game", launch: [("macos", "64")]),
            App(appid: 115110, name: "Stacking", type: "game", oslist: "windows,macos,linux"),
            App(appid: 570940, name: "DARK SOULS™: REMASTERED", type: "game"),
        ]))
        XCTAssertEqual(SteamOwnedLibrary.games(steamRoot: root).map(\.macBuild), [.absent, .runnable, .only32Bit])
    }

    /// The programs Windows Steam starts (highball#963), shaped on real entries: Bannerlord's
    /// (api.steamcmd.net, 2026-12-25) names its launcher for Windows and another program for
    /// Linux, PEAK's (this Mac's Gaming environment) are keyed 5, 6, 8 and 9 with 9 for Linux,
    /// and an entry naming no system (The Sims Legacy Collection's) is Windows Steam's too.
    /// The ordering app is made up.
    func testReadsTheProgramsWindowsSteamStarts() throws {
        let file = { (v29: Bool) in self.appinfo([
            App(appid: 261550, name: "Mount & Blade II: Bannerlord", type: "game", programs: [
                ("1", "windows", "bin\\Win64_Shipping_Client\\TaleWorlds.MountAndBlade.Launcher.exe"),
                ("2", "linux", "bin/Win64_Shipping_Client/Bannerlord.Native.exe"),
            ]),
            App(appid: 3527290, name: "PEAK", type: "game", programs: [
                ("5", "windows", "PEAK.exe"), ("6", "windows", "PEAK.exe"), ("8", "windows", "PEAK.exe"), ("9", "linux", "PEAK.exe"),
            ]),
            App(appid: 1, name: "Ordering", type: "game", programs: [
                ("10", "windows", "Third.exe"), ("2", "windows", "First.exe"), ("9", "", "Second.exe"),
            ]),
            App(appid: 3314060, name: "The Sims Legacy Collection", type: "game", programs: [("0", "", "Sims.exe")]),
            App(appid: 4280860, name: "Warhammer: Dark Omen", type: "game", launch: [("macos", "64")],
                programs: [("1", "windows", "PRG_ENG/DarkOmen.exe")]),
        ], v29: v29) }
        for v29 in [true, false] {
            let parsed = try SteamAppInfo.parse(file(v29))
            XCTAssertEqual(parsed[261550]?.windowsLaunchExecutables, ["bin\\Win64_Shipping_Client\\TaleWorlds.MountAndBlade.Launcher.exe"])
            XCTAssertEqual(parsed[3527290]?.windowsLaunchExecutables, ["PEAK.exe", "PEAK.exe", "PEAK.exe"])
            XCTAssertEqual(parsed[1]?.windowsLaunchExecutables, ["First.exe", "Second.exe", "Third.exe"], "in the order of the keys as numbers")
            XCTAssertEqual(parsed[3314060]?.windowsLaunchExecutables, ["Sims.exe"])
            XCTAssertEqual(parsed[4280860]?.windowsLaunchExecutables, ["PRG_ENG/DarkOmen.exe"], "a macOS entry without a program is no Windows one")
            XCTAssertEqual(parsed[4280860]?.macLaunchArchs, ["64"])
        }
        XCTAssertEqual(try SteamAppInfo.parse(appinfo(apps))[570940]?.windowsLaunchExecutables, [], "no launch entries, no programs")
    }

    func testReadsV28InlineKeys() throws {
        let parsed = try SteamAppInfo.parse(appinfo(apps, v29: false))
        XCTAssertEqual(parsed[1145361]?.type, "Music")
    }

    func testIdentityUsesSteamWindowsExecutableInsideTheInstall() throws {
        let info = try SteamAppInfo.parse(appinfo([
            App(appid: 1, name: "Title", type: "game",
                programs: [("0", "windows", "folder\\Title.exe"), ("1", "linux", "linux.exe"), ("2", "", "../out.exe")])
        ]))
        let names = try XCTUnwrap(info[1]?.windowsLaunchExecutables)
        XCTAssertEqual(names, ["folder\\Title.exe", "../out.exe"])

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let game = root.appending(path: "game")
        let exe = game.appending(path: "folder/Title.exe")
        try FileManager.default.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: exe)
        try Data().write(to: root.appending(path: "out.exe"))
        let real = try XCTUnwrap(realpath(exe.path, nil))
        defer { free(real) }
        XCTAssertEqual(SteamGameIdentity.launchPaths(names, in: game), [String(cString: real)])
    }

    func testIdentityMapAgreesWithTheWineLoaderForTmpAliases() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let exe = root.appending(path: "Game.exe")
        try Data().write(to: exe)
        let alias = URL(fileURLWithPath: "/tmp", isDirectory: true).appending(path: root.lastPathComponent)
        XCTAssertEqual(SteamGameIdentity.launchPaths(["Game.exe"], in: alias), [exe.path])
        XCTAssertEqual(SteamGameIdentity.launchPaths(["Game.exe"], in: root), [exe.path])
    }

    func testOnlySkipsTheRest() throws {
        let parsed = try SteamAppInfo.parse(appinfo(apps), only: [570940])
        XCTAssertEqual(Array(parsed.keys), [570940])
    }

    // MARK: The sharded database (highball#951)

    /// One shard as Steam's client of December 2026 writes it: header, an 80-byte index row per
    /// app, the key strings, then per app a 20-byte SHA-1 and its KeyValues tree.
    private func shard(_ apps: [App], number: UInt32 = 0) -> Data {
        let keys = ["appinfo", "appid", "common", "name", "type", "oslist", "parent"]
        func key(_ k: String) -> [UInt8] { le(UInt32(keys.firstIndex(of: k)!)) }
        func str(_ k: String, _ v: String) -> [UInt8] { [0x01] + key(k) + Array(v.utf8) + [0] }
        func int(_ k: String, _ v: UInt32) -> [UInt8] { [0x02] + key(k) + le(v) }
        func obj(_ k: String, _ body: [UInt8]) -> [UInt8] { [0x00] + key(k) + body + [0x08] }
        var index = [UInt8](), data = [UInt8]()
        for app in apps {
            var common = str("name", app.name) + str("type", app.type) + str("oslist", app.oslist)
            if let parent = app.parent { common += int("parent", parent) }
            let entry: [UInt8] = [UInt8](repeating: 0xAB, count: 20) + obj("appinfo", int("appid", app.appid) + obj("common", common)) + [0x08]
            var row: [UInt8] = le(app.appid) + le(UInt32(data.count)) + le(UInt32(entry.count)) + le(UInt32(64)) + le(UInt32(42_000_000))
                + le(UInt32(1_797_600_000)) + le(UInt64(0))
            row += [UInt8](repeating: 0, count: 80 - row.count)
            index += row; data += entry
        }
        let strings: [UInt8] = keys.flatMap { Array($0.utf8) + [0] }
        var out: [UInt8] = le(SteamAppInfo.magicShard) + le(UInt32(1)) + le(number) + le(UInt32(256)) + le(UInt32(apps.count))
        out += le(UInt32(index.count)) + le(UInt32(keys.count)) + le(UInt32(strings.count)) + le(UInt32(data.count))
        out += [UInt8](repeating: 0, count: 8)
        return Data(out + index + strings + data)
    }

    func testReadsAShard() throws {
        let parsed = try SteamAppInfo.parse(shard(apps))
        XCTAssertEqual(parsed[1145360], SteamAppInfo.App(name: "Hades", type: "Game", oslist: "windows,macos"))
        XCTAssertEqual(parsed.count, 4)
        XCTAssertEqual(Array(try SteamAppInfo.parse(shard(apps), only: [570940]).keys), [570940])
        XCTAssertEqual(try SteamAppInfo.parse(shard([])), [:], "most shards of a small library hold no app")
        let whole = shard(apps)
        XCTAssertThrowsError(try SteamAppInfo.parse(whole.prefix(whole.count - 10)))
    }

    /// The client of December 2026 removed appinfo.vdf for 256 shards in appcache/appinfo, and the
    /// library then showed only installed games. Shards win over an appinfo.vdf left beside them,
    /// a shard that doesn't read is skipped, and the change check follows the shards.
    func testOwnedGamesFromTheShards() throws {
        let root = try steamRoot(owned: [1145360, 570940, 1145361], appinfo: appinfo([App(appid: 1145360, name: "Old name", type: "Game")]))
        let folder = root.appending(path: "appcache/appinfo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try shard([apps[0], apps[2]], number: 0).write(to: folder.appending(path: "appinfo_00.vdf"))
        try shard([apps[1]], number: 1).write(to: folder.appending(path: "appinfo_01.vdf"))
        try Data([0x2A, 0x44, 0x56, 0x07, 1]).write(to: folder.appending(path: "appinfo_02.vdf"))   // being written
        XCTAssertEqual(SteamOwnedLibrary.games(steamRoot: root).map(\.name), ["DARK SOULS™: REMASTERED", "Hades"])

        let before = SteamOwnedLibrary.signature(steamRoot: root)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: folder.appending(path: "appinfo_01.vdf").path)
        XCTAssertNotEqual(SteamOwnedLibrary.signature(steamRoot: root), before, "a shard Steam rewrote changes the signature")

        try FileManager.default.removeItem(at: folder.appending(path: "appinfo_00.vdf"))
        try FileManager.default.removeItem(at: folder.appending(path: "appinfo_01.vdf"))
        XCTAssertThrowsError(try SteamAppInfo.read(steamRoot: root), "no shard reads")
    }

    func testRejectsUnknownAndTruncatedFiles() throws {
        XCTAssertThrowsError(try SteamAppInfo.parse(Data([1, 2, 3, 4, 5, 6, 7, 8])))
        let whole = appinfo(apps)
        XCTAssertThrowsError(try SteamAppInfo.parse(whole.prefix(whole.count / 2)))
    }

    // MARK: librarycache + appinfo

    private func steamRoot(owned: [Int], appinfo data: Data?) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "hb-owned-\(UUID())/Steam")
        for appid in owned {
            try FileManager.default.createDirectory(at: root.appending(path: "appcache/librarycache/\(appid)"),
                                                    withIntermediateDirectories: true)
        }
        if let data { try data.write(to: root.appending(path: "appcache/appinfo.vdf")) }
        addTeardownBlock { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        return root
    }

    func testOwnedGamesAreLibraryAppsOfTypeGame() throws {
        // 999 has artwork but no appinfo row yet: skipped rather than shown nameless.
        let root = try steamRoot(owned: [1145360, 570940, 1145361, 228980, 999], appinfo: appinfo(apps))
        let games = SteamOwnedLibrary.games(steamRoot: root)
        XCTAssertEqual(games.map(\.appid), [570940, 1145360], "games only, by name")
        XCTAssertEqual(games.map(\.listsMac), [false, true], "appinfo's oslist, for MacFlagStore")
        XCTAssertEqual(games.first?.capsuleImage.absoluteString,
                       "https://cdn.akamai.steamstatic.com/steam/apps/570940/library_600x900.jpg")
    }

    func testDemosStayInTheLibraryLikeGames() throws {
        // A demo installed on a drive that is now unplugged is still owned (highball#432).
        let root = try steamRoot(owned: [3460730, 570940, 1145361], appinfo: appinfo([
            App(appid: 3460730, name: "SlashZero Demo", type: "Demo"), App(appid: 570940, name: "DSR", type: "game"),
            App(appid: 1145361, name: "Hades Soundtrack", type: "Music")]))
        XCTAssertEqual(SteamOwnedLibrary.games(steamRoot: root).map(\.appid), [570940, 3460730], "games and demos, by name")
    }

    func testADemoOfAnOwnedGameIsLeftOut() throws {
        // Fireside Feelings and its demo were both owned and both listed (highball#432); a demo
        // whose game the account lacks stays.
        let root = try steamRoot(owned: [2990600, 3163380, 3460730], appinfo: appinfo([
            App(appid: 2990600, name: "Fireside Feelings", type: "Game"),
            App(appid: 3163380, name: "Fireside Feelings Demo", type: "Demo", parent: 2990600),
            App(appid: 3460730, name: "SlashZero Demo", type: "Demo", parent: 3460720)]))
        XCTAssertEqual(SteamOwnedLibrary.games(steamRoot: root).map(\.appid), [2990600, 3460730])
    }

    /// A packageinfo.vdf v40 naming each package's apps.
    private func packageInfo(_ packages: [(id: Int, apps: [Int])]) -> Data {
        var bytes = SteamBinary.u32(0x0656_5528) + SteamBinary.u32(1)
        for p in packages {
            let body: [(String, SteamBinary.Value)] = [
                ("packageid", .int(Int32(p.id))),
                ("appids", .object(p.apps.enumerated().map { (String($0.offset), .int(Int32($0.element))) }))]
            bytes += SteamBinary.u32(UInt32(p.id)) + [UInt8](repeating: 0, count: 20 + 4 + 8) + SteamBinary.object([(String(p.id), .object(body))])
        }
        return Data(bytes + SteamBinary.u32(0xFFFF_FFFF))
    }

    func testADemoOnlySteamsOwnPackageLicensesIsLeftOut() throws {
        // Package 0 is every account's: Steam keeps librarycache folders for its old demos and
        // leaves them out of its own library (highball#791). A demo the player added has a
        // package of its own and stays, and package 0's games are not affected.
        let root = try steamRoot(owned: [22150, 410, 570, 3460730, 570940], appinfo: appinfo([
            App(appid: 22150, name: "Europa Universalis III Demo", type: "Demo"),
            App(appid: 410, name: "Portal: First Slice", type: "Demo"),
            App(appid: 570, name: "Dota 2", type: "Game"),
            App(appid: 3460730, name: "SlashZero Demo", type: "Demo"),
            App(appid: 570940, name: "DSR", type: "Game")]))
        try packageInfo([(0, [22150, 410, 570]), (1491674, [3460730]), (210000, [570940])])
            .write(to: root.appending(path: "appcache/packageinfo.vdf"))
        XCTAssertEqual(SteamOwnedLibrary.games(steamRoot: root).map(\.appid), [570, 570940, 3460730])
    }

    func testDemosStayWhenPackageinfoCannotBeRead() throws {
        // No packageinfo.vdf to tell them apart: every demo stays, as before.
        let root = try steamRoot(owned: [22150, 3460730], appinfo: appinfo([
            App(appid: 22150, name: "Europa Universalis III Demo", type: "Demo"),
            App(appid: 3460730, name: "SlashZero Demo", type: "Demo")]))
        XCTAssertEqual(SteamOwnedLibrary.games(steamRoot: root).map(\.appid), [22150, 3460730])
    }

    func testPrefersTheClientsCachedArtwork() throws {
        let root = try steamRoot(owned: [2062430, 570940], appinfo: appinfo([
            App(appid: 2062430, name: "BALL x PIT", type: "game"), App(appid: 570940, name: "DSR", type: "game")]))
        let cache = root.appending(path: "appcache/librarycache")
        // BALL x PIT keeps its cover one level down under a hash, as the client writes it.
        let hashed = cache.appending(path: "2062430/b6cabe1940c55119820eee4ed2d0b604bd5b3af4")
        try FileManager.default.createDirectory(at: hashed, withIntermediateDirectories: true)
        try Data([0xFF]).write(to: hashed.appending(path: "library_600x900.jpg"))
        try Data([0xFF]).write(to: cache.appending(path: "2062430/library_header.jpg"))
        let games = SteamOwnedLibrary.games(steamRoot: root)
        let ball = try XCTUnwrap(games.first { $0.appid == 2062430 })
        XCTAssertEqual(ball.capsuleImage.lastPathComponent, "library_600x900.jpg")
        XCTAssertTrue(ball.capsuleImage.isFileURL)
        XCTAssertTrue(ball.headerImage.isFileURL)
        let dsr = try XCTUnwrap(games.first { $0.appid == 570940 })
        XCTAssertEqual(dsr.capsuleImage.host, "cdn.akamai.steamstatic.com", "no local art: the CDN")
    }

    /// When a game first appeared in the library: when the client made its librarycache folder
    /// (SteamAccounts.earlyArrivals).
    func testCachedAtIsWhenTheLibraryCacheFolderWasMade() throws {
        let root = try steamRoot(owned: [1145360, 570940], appinfo: appinfo(apps))
        let made = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.creationDate: made],
                                              ofItemAtPath: root.appending(path: "appcache/librarycache/570940").path)
        let games = SteamOwnedLibrary.games(steamRoot: root)
        let dsr = try XCTUnwrap(games.first { $0.appid == 570940 }?.cachedAt)
        XCTAssertEqual(dsr.timeIntervalSince1970, made.timeIntervalSince1970, accuracy: 1)
        let hades = try XCTUnwrap(games.first { $0.appid == 1145360 }?.cachedAt)
        XCTAssertGreaterThan(hades, made, "a folder made just now")
    }

    func testNothingBeforeFirstSignIn() throws {
        XCTAssertEqual(SteamOwnedLibrary.games(steamRoot: try steamRoot(owned: [], appinfo: nil)), [])
        XCTAssertEqual(SteamOwnedLibrary.games(steamRoot: try steamRoot(owned: [570940], appinfo: nil)), [])
    }

    func testSignatureChangesAsTheLibraryLoads() throws {
        let root = try steamRoot(owned: [570940], appinfo: appinfo(apps))
        let before = SteamOwnedLibrary.signature(steamRoot: root)
        try FileManager.default.createDirectory(at: root.appending(path: "appcache/librarycache/1145360"), withIntermediateDirectories: true)
        XCTAssertNotEqual(SteamOwnedLibrary.signature(steamRoot: root), before)
        XCTAssertEqual(SteamOwnedLibrary.signature(steamRoot: root), SteamOwnedLibrary.signature(steamRoot: root))
    }

    // MARK: LibraryIndex

    private func bottle(_ name: String) -> Bottle {
        Bottle(url: URL(fileURLWithPath: "/tmp/hb-lib-tests/bottles/\(name)"), settings: BottleSettings(name: name, engineID: "e"))
    }

    func testOwnedOnlyGamesJoinTheLibraryOnce() {
        let a = bottle("a"), b = bottle("b")
        let installed = SteamGame(appid: 570940, name: "DARK SOULS™: REMASTERED", installdir: "DSR", sizeOnDisk: 1, stateFlags: 4, lastPlayed: nil)
        let hades = OwnedSteamGame(appid: 1145360, name: "Hades")
        let dsr = OwnedSteamGame(appid: 570940, name: "DARK SOULS™: REMASTERED")
        let items = LibraryIndex.build(
            bottles: [b, a],
            steamByBottle: ["b": [installed]],
            steamOwnedByBottle: ["a": [hades, dsr], "b": [hades, dsr]],
            epicOwned: [], epicInstalls: [:])
        XCTAssertEqual(items.map(\.id), ["steam:570940", "steam:1145360"], "one tile per game")
        let dsrItem = items.first { $0.steamAppID == 570940 }!
        XCTAssertTrue(dsrItem.installed, "the installed copy wins over the owned entry")
        XCTAssertEqual(dsrItem.bottleName, "b")
        let hadesItem = items.first { $0.steamAppID == 1145360 }!
        XCTAssertFalse(hadesItem.installed)
        XCTAssertEqual(hadesItem.bottleName, "a", "owned-only games live in the first bottle by name")
    }

    func testSteamForMacInstallsCountAsInstalled() {
        let a = bottle("a"), b = bottle("b")
        let windows = SteamGame(appid: 570940, name: "DARK SOULS™: REMASTERED", installdir: "DSR", sizeOnDisk: 1, stateFlags: 4, lastPlayed: nil)
        let played = Date(timeIntervalSince1970: 1_790_000_000)
        func mac(_ appid: Int, _ name: String, _ lastPlayed: Date? = nil) -> SteamGame {
            SteamGame(appid: appid, name: name, installdir: name, sizeOnDisk: 1, stateFlags: 4, lastPlayed: lastPlayed)
        }
        let items = LibraryIndex.build(
            bottles: [b, a],
            steamByBottle: ["b": [windows]],
            steamOwnedByBottle: ["a": [OwnedSteamGame(appid: 1145360, name: "Hades")]],
            macInstalled: [mac(570940, "DARK SOULS™: REMASTERED"), mac(1145360, "Hades", played), mac(268910, "Cuphead")],
            epicOwned: [], epicInstalls: [:])
        XCTAssertEqual(items.map(\.id), ["steam:268910", "steam:570940", "steam:1145360"], "one tile per game, Mac or not")
        let dsr = items.first { $0.steamAppID == 570940 }!
        XCTAssertTrue(dsr.installed && dsr.installedOnMac, "both builds")
        let hades = items.first { $0.steamAppID == 1145360 }!
        XCTAssertFalse(hades.installed)
        XCTAssertTrue(hades.installedAnywhere)
        XCTAssertEqual(hades.lastPlayed, played, "Steam for Mac's LastPlayed feeds Continue")
        let cuphead = items.first { $0.steamAppID == 268910 }!
        XCTAssertTrue(cuphead.installedOnMac, "no bottle knows it: a tile of its own")
        XCTAssertEqual(cuphead.bottleName, "a", "homed where a Windows install would go")
    }
}
