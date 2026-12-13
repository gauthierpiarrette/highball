import XCTest
@testable import HighballKit

final class MacSteamBuildTests: EnglishCopyTestCase {
    private func entry(_ json: String) throws -> GameDBEntry {
        try JSONDecoder().decode(GameDBEntry.self, from: Data(json.utf8))
    }

    // MARK: Mac builds on Steam

    func testStoreFlagAloneMarksIt() {
        XCTAssertEqual(MacSteamBuild.resolve(entry: nil, storeMac: true), .onStore)
        XCTAssertNil(MacSteamBuild.resolve(entry: nil, storeMac: false))
        XCTAssertNil(MacSteamBuild.resolve(entry: nil, storeMac: nil), "not asked yet is not a Mac build")
    }

    func testRowNamingSteamMarksIt() throws {
        let hades = try entry(#"{"id":"hades-ii","title":"Hades II","steam_appid":1145350,"status":"community","nativeMac":{"available":true,"where":"Steam","note":"Native Apple Silicon build, macOS 12 and M1 or later."}}"#)
        XCTAssertEqual(MacSteamBuild.resolve(entry: hades, storeMac: nil), .inDatabase)
        // Rows list every store; Steam among them is enough.
        let cyberpunk = try entry(#"{"id":"cyberpunk-2077","title":"Cyberpunk 2077","steam_appid":1091500,"status":"community","nativeMac":{"available":true,"where":"Steam, Mac App Store, GOG, Epic"}}"#)
        XCTAssertEqual(MacSteamBuild.resolve(entry: cyberpunk, storeMac: nil), .inDatabase)
    }

    func testInstalledInSteamForMacNeedsNoOneElse() throws {
        XCTAssertEqual(MacSteamBuild.resolve(entry: nil, storeMac: nil, installedOnMac: true), .installed)
        let retired = try entry(#"{"id":"x","title":"X","steam_appid":1,"status":"community","nativeMac":{"available":false}}"#)
        XCTAssertEqual(MacSteamBuild.resolve(entry: retired, storeMac: false, installedOnMac: true), .installed,
                       "it's installed and the player has it: that outranks any row")
    }

    /// The Binding of Isaac's Mac build stops at Afterbirth+; Repentance is Windows only, so a player
    /// who owns it was sent to the old game (highball#223). A row saying the Mac build is not the one
    /// to play puts the Windows build first even with the Mac one installed; nothing else changes.
    func testARowCanPutTheWindowsBuildFirstOverAnInstalledMacOne() throws {
        let isaac = try entry(#"{"id":"the-binding-of-isaac-rebirth","title":"Isaac","steam_appid":250900,"status":"community","nativeMac":{"available":false,"where":"Steam"}}"#)
        let hades = try entry(#"{"id":"hades-ii","title":"Hades II","steam_appid":1145350,"status":"community","nativeMac":{"available":true,"where":"Steam"}}"#)
        XCTAssertFalse(MacSteamBuild.leads(entry: isaac, installedOnMac: true), "the Windows build leads")
        XCTAssertTrue(MacSteamBuild.leads(entry: hades, installedOnMac: true))
        XCTAssertTrue(MacSteamBuild.leads(entry: nil, installedOnMac: true), "no row: an installed Mac build leads as before")
        XCTAssertFalse(MacSteamBuild.leads(entry: hades, installedOnMac: false), "nothing installed on the Mac side")
    }

    // MARK: Steam for Mac's installs

    private func macSteam(_ manifests: [String: [(Int, String, Int)]], extraLibrary: URL? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "hb-macsteam-\(UUID())/Steam")
        addTeardownBlock { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        for (library, games) in manifests {
            let dir = (library == "root" ? root : root.deletingLastPathComponent().appending(path: library)).appending(path: "steamapps")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (appid, name, flags) in games {
                try #""AppState" { "appid" "\#(appid)" "name" "\#(name)" "StateFlags" "\#(flags)" "installdir" "\#(name)" }"#
                    .write(to: dir.appending(path: "appmanifest_\(appid).acf"), atomically: true, encoding: .utf8)
            }
        }
        let other = root.deletingLastPathComponent().appending(path: "External Drive")
        try #"""
        "libraryfolders" { "0" { "path" "\#(root.path)" } "1" { "path" "\#(other.path)" } }
        """#.write(to: root.appending(path: "steamapps/libraryfolders.vdf"), atomically: true, encoding: .utf8)
        return root
    }

    func testReadsEveryMacLibraryFolderAndOnlyFinishedInstalls() throws {
        let root = try macSteam([
            "root": [(2379780, "Balatro", 4), (268910, "Cuphead", 1026), (228980, "Steamworks Common Redistributables", 4)],
            "External Drive": [(588650, "Dead Cells", 4), (2379780, "Balatro", 4)],
        ])
        XCTAssertEqual(MacSteam.steamappsDirectories(root: root).count, 2, "the root listed again isn't a second library")
        XCTAssertEqual(MacSteam.installedGames(root: root).map(\.appid), [2379780, 588650],
                       "Cuphead is still downloading; redistributables aren't a game; one Balatro")
    }

    /// A library folder both clients use shows Steam for Mac the Windows client's manifests. Those
    /// are the environment's games, not Mac installs: Forza Horizon 6 got "Play on Mac" (2026-10-09).
    func testAManifestTheWindowsClientWroteIsNoMacInstall() throws {
        let root = try macSteam(["root": [(2379780, "Balatro", 4)]])
        let dir = root.appending(path: "steamapps")
        try #""AppState" { "appid" "2483190" "name" "Forza Horizon 6" "StateFlags" "4" "installdir" "ForzaHorizon6" "LauncherPath" "C:\\Program Files (x86)\\Steam\\steam.exe" }"#
            .write(to: dir.appending(path: "appmanifest_2483190.acf"), atomically: true, encoding: .utf8)
        try #""AppState" { "appid" "588650" "name" "Dead Cells" "StateFlags" "4" "installdir" "Dead Cells" "LauncherPath" "/Users/me/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steam_osx" }"#
            .write(to: dir.appending(path: "appmanifest_588650.acf"), atomically: true, encoding: .utf8)
        XCTAssertEqual(MacSteam.installedGames(root: root).map(\.appid), [2379780, 588650],
                       "the Windows client's Forza is left out, a Mac path or no path counts as before")
        let forza = try XCTUnwrap(SteamLibrary.parseManifest(dir.appending(path: "appmanifest_2483190.acf")))
        XCTAssertTrue(forza.installedByWindowsSteam)
        XCTAssertFalse(try XCTUnwrap(SteamLibrary.parseManifest(dir.appending(path: "appmanifest_588650.acf"))).installedByWindowsSteam)
    }

    /// The strip's Quit asks the apps running from the game's folder to quit. Without the library
    /// the folder was unknown, so Quit found nothing for any Steam for Mac game (highball#881).
    func testEachInstallKnowsItsFolder() throws {
        let root = try macSteam([
            "root": [(2379780, "Balatro", 4)],
            "External Drive": [(588650, "Dead Cells", 4)],
        ])
        let folders = Dictionary(uniqueKeysWithValues: MacSteam.installedGames(root: root).map { ($0.appid, $0.installFolder?.standardizedFileURL.path) })
        XCTAssertEqual(folders[2379780], root.appending(path: "steamapps/common/Balatro").standardizedFileURL.path)
        XCTAssertEqual(folders[588650], root.deletingLastPathComponent().appending(path: "External Drive/steamapps/common/Dead Cells").standardizedFileURL.path)
    }

    func testNoSteamForMacIsNothingInstalled() {
        let nowhere = FileManager.default.temporaryDirectory.appending(path: "hb-nosteam-\(UUID())")
        XCTAssertEqual(MacSteam.installedGames(root: nowhere), [])
    }

    func testOnlyValvesAppCountsAsSteamForMac() {
        let wrapper = URL(fileURLWithPath: "/Users/me/Applications/Wine/Steam.app")
        let steam = URL(fileURLWithPath: "/Applications/Steam.app")
        let ids = [wrapper: "com.wine.wine.steam", steam: "com.valvesoftware.steam"]
        XCTAssertEqual(MacSteam.app(among: [wrapper, steam], bundleID: { ids[$0] }), steam,
                       "a Wine wrapper ahead of it doesn't hide Steam for Mac")
        XCTAssertNil(MacSteam.app(among: [wrapper], bundleID: { ids[$0] }),
                     "a Wine wrapper alone isn't Steam for Mac")
        XCTAssertNil(MacSteam.app(among: []))
    }

    /// Steam's own data, read the way Steam for Mac reads it, decides before the store page.
    /// LEGO Jurassic World's store page leaves macOS out while Steam for Mac installs its 64-bit
    /// build (highball#310), and Stacking's store page lists macOS for a 32-bit build no current
    /// Mac runs, so the Windows version has to lead (highball#316).
    func testSteamsOwnDataDecidesBeforeTheStorePage() throws {
        XCTAssertEqual(MacSteamBuild.resolve(entry: nil, storeMac: false, appInfo: .runnable), .inAppInfo)
        XCTAssertEqual(MacSteamBuild.resolve(entry: nil, storeMac: nil, appInfo: .runnable), .inAppInfo)
        XCTAssertNil(MacSteamBuild.resolve(entry: nil, storeMac: true, appInfo: .only32Bit), "a 32-bit Mac build is no Mac build")
        XCTAssertEqual(MacSteamBuild.resolve(entry: nil, storeMac: true, appInfo: .absent), .onStore, "no Mac data: the store as before")
        XCTAssertEqual(MacSteamBuild.resolve(entry: nil, storeMac: true, appInfo: nil), .onStore, "data not in hand: the store as before")
        XCTAssertNil(MacSteamBuild.resolve(entry: nil, storeMac: false, appInfo: .absent))

        // A curated row still wins both ways.
        let curated = try entry(#"{"id":"x","title":"X","steam_appid":1,"status":"community","nativeMac":{"available":true,"where":"Steam"}}"#)
        XCTAssertEqual(MacSteamBuild.resolve(entry: curated, storeMac: nil, appInfo: .only32Bit), .inDatabase)
        let retired = try entry(#"{"id":"x","title":"X","steam_appid":1,"status":"community","nativeMac":{"available":false}}"#)
        XCTAssertNil(MacSteamBuild.resolve(entry: retired, storeMac: nil, appInfo: .runnable))
    }

    func testAnInstalled32BitMacBuildDoesNotLead() throws {
        XCTAssertEqual(MacSteamBuild.resolve(entry: nil, storeMac: nil, installedOnMac: true, appInfo: .only32Bit), .installed,
                       "it is installed, the page says so")
        XCTAssertFalse(MacSteamBuild.leads(entry: nil, installedOnMac: true, appInfo: .only32Bit), "but it can't run, so Play is the Windows one")
        XCTAssertTrue(MacSteamBuild.leads(entry: nil, installedOnMac: true, appInfo: .runnable))
        let curated = try entry(#"{"id":"x","title":"X","steam_appid":1,"status":"community","nativeMac":{"available":true,"where":"Steam"}}"#)
        XCTAssertTrue(MacSteamBuild.leads(entry: curated, installedOnMac: true, appInfo: .only32Bit), "a curated row outranks the data")
    }

    func testReadsSteamsMacMarks() {
        XCTAssertEqual(MacAppInfoBuild(oslist: "windows,macos", osextended: "macos64,macosnotarized", macLaunchArchs: []), .runnable)
        XCTAssertEqual(MacAppInfoBuild(oslist: "windows,macos", osextended: "macosapplesilicon", macLaunchArchs: []), .runnable)
        XCTAssertEqual(MacAppInfoBuild(oslist: "windows", osextended: "", macLaunchArchs: ["64"]), .runnable)
        XCTAssertEqual(MacAppInfoBuild(oslist: "windows,macos,linux", osextended: nil, macLaunchArchs: [""]), .only32Bit)
        XCTAssertEqual(MacAppInfoBuild(oslist: "windows,macos", osextended: "", macLaunchArchs: []), .only32Bit)
        XCTAssertEqual(MacAppInfoBuild(oslist: "windows", osextended: nil, macLaunchArchs: [""]), .only32Bit,
                       "a macOS launch entry is a Mac build even when oslist forgets it")
        XCTAssertEqual(MacAppInfoBuild(oslist: "windows,linux", osextended: "", macLaunchArchs: []), .absent)
        XCTAssertEqual(MacAppInfoBuild(oslist: nil, osextended: nil, macLaunchArchs: []), .absent)
    }

    func testRowCanRetireAPortTheStoreStillLists() throws {
        let retired = try entry(#"{"id":"x","title":"X","steam_appid":1,"status":"community","nativeMac":{"available":false,"note":"32-bit, stopped running with Catalina"}}"#)
        XCTAssertNil(MacSteamBuild.resolve(entry: retired, storeMac: true))
    }

    func testEditionSoldElsewhereIsNotMarked() throws {
        // Death Stranding's Mac edition is a separate Mac App Store purchase: not marked.
        let ds = try entry(#"{"id":"death-stranding","title":"Death Stranding","steam_appid":1190460,"status":"community","nativeMac":{"available":true,"where":"Mac App Store only","note":"A native Director's Cut exists on the Mac App Store."}}"#)
        XCTAssertNil(MacSteamBuild.resolve(entry: ds, storeMac: false))
    }

    // MARK: store

    func testParsesStorePlatforms() {
        let portal = #"{"400":{"success":true,"data":{"platforms":{"windows":true,"mac":false,"linux":true}}}}"#
        let hades = #"{"1145360":{"success":true,"data":{"platforms":{"windows":true,"mac":true,"linux":false}}}}"#
        XCTAssertEqual(MacFlagStore.parse(Data(portal.utf8)), false)
        XCTAssertEqual(MacFlagStore.parse(Data(hades.utf8)), true)
        XCTAssertNil(MacFlagStore.parse(Data(#"{"999":{"success":false}}"#.utf8)), "no store page is not a no")
        XCTAssertNil(MacFlagStore.parse(Data("<html>".utf8)))
    }

    func testAsksOnlyAboutGamesAppinfoListsForMacOS() {
        // 1145350 lists macOS, 570940 doesn't, 400 isn't in the owned list yet: asked, unknown.
        XCTAssertEqual(MacFlagStore.worthAsking([1145350, 570940, 400], listsMac: [1145350: true, 570940: false]),
                       [1145350, 400])
    }

    func testCacheKeepsTwoWeeks() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-flags-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = MacFlagStore(file: file)
        let then = Date(timeIntervalSince1970: 1_790_000_000)
        store.save([400: false, 1145360: true], now: then)
        XCTAssertEqual(store.load(now: then.addingTimeInterval(13 * 86400)), [400: false, 1145360: true])
        XCTAssertEqual(store.load(now: then.addingTimeInterval(15 * 86400)), [:])
    }

    func testCorruptCacheIsEmpty() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "mac-flags-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(MacFlagStore(file: file).load(), [:])
    }

    // MARK: page copy

    func testPageCopyNamesSourceAndRequirements() throws {
        XCTAssertNil(GamePageCopy.macBuild(nil, entry: nil, myChip: "Apple M1 Pro", macOS: "26.6.2"))

        let hades = try entry(#"{"id":"hades-ii","title":"Hades II","steam_appid":1145350,"status":"community","nativeMac":{"available":true,"where":"Steam","note":"Native Apple Silicon build, macOS 12 and M1 or later."}}"#)
        let fromRow = try XCTUnwrap(GamePageCopy.macBuild(.inDatabase, entry: hades, myChip: "Apple M1 Pro", macOS: "26.6.2"))
        XCTAssertEqual(fromRow.headline, "There is a native Mac build on Steam.")
        XCTAssertEqual(fromRow.requirements, "Native Apple Silicon build, macOS 12 and M1 or later.")
        XCTAssertEqual(fromRow.yourMac, "Your Mac is an M1 Pro on macOS 26.6.2.")
        XCTAssertEqual(fromRow.source, "From the compatibility database.")

        let fromStore = try XCTUnwrap(GamePageCopy.macBuild(.onStore, entry: nil, myChip: "Apple M1 Pro", macOS: "26.6.2"))
        XCTAssertNil(fromStore.requirements)
        XCTAssertEqual(fromStore.source, "Steam's store page lists macOS for it.")

        let fromData = try XCTUnwrap(GamePageCopy.macBuild(.inAppInfo, entry: nil, myChip: "Apple M1 Pro", macOS: "26.6.2"))
        XCTAssertEqual(fromData.headline, "There is a native Mac build on Steam.")
        XCTAssertEqual(fromData.source, "Steam's own data marks a Mac build that runs on current macOS.")

        let installed = try XCTUnwrap(GamePageCopy.macBuild(.installed, entry: hades, myChip: "Apple M1 Pro", macOS: "26.6.2"))
        XCTAssertEqual(installed.headline, "Installed in Steam for Mac.")
        XCTAssertEqual(installed.requirements, "Native Apple Silicon build, macOS 12 and M1 or later.")
        XCTAssertEqual(installed.source, "Steam for Mac lists it as installed.")
    }

    func testA32BitMacVersionIsExplainedOnce() throws {
        // highball#316: the Mac button vanished for 32-bit Mac builds with no word about why.
        XCTAssertNotNil(GamePageCopy.outdatedMacBuild(appInfo: .only32Bit, entry: nil))
        XCTAssertNil(GamePageCopy.outdatedMacBuild(appInfo: .runnable, entry: nil))
        XCTAssertNil(GamePageCopy.outdatedMacBuild(appInfo: .absent, entry: nil))
        XCTAssertNil(GamePageCopy.outdatedMacBuild(appInfo: nil, entry: nil))
        let curated = try entry(#"{"id":"x","title":"X","steam_appid":1,"status":"community","nativeMac":{"available":true,"where":"Steam"}}"#)
        XCTAssertNil(GamePageCopy.outdatedMacBuild(appInfo: .only32Bit, entry: curated), "a row about the Mac version decides")
    }

    // MARK: Mac builds GOG and Epic list

    /// A row saying the Mac build is not the one to play outranks the store's listing, as for Steam.
    func testRowSayingNoOutranksAStoreListing() throws {
        let isaac = try entry(#"{"id":"the-binding-of-isaac-rebirth","title":"Isaac","steam_appid":250900,"status":"community","nativeMac":{"available":false,"where":"Steam"}}"#)
        let cyberpunk = try entry(#"{"id":"cyberpunk-2077","title":"Cyberpunk 2077","steam_appid":1091500,"status":"community","nativeMac":{"available":true,"where":"Steam, Mac App Store, GOG, Epic"}}"#)
        XCTAssertFalse(StoreMacBuild.listed(true, entry: isaac))
        XCTAssertTrue(StoreMacBuild.listed(true, entry: cyberpunk))
        XCTAssertTrue(StoreMacBuild.listed(true, entry: nil))
        XCTAssertFalse(StoreMacBuild.listed(false, entry: cyberpunk), "a row does not make a listing")
    }

    func testInstalledStoreMacBuildLeadsUnlessTheRowOrItsExecutableSaysNo() throws {
        let isaac = try entry(#"{"id":"the-binding-of-isaac-rebirth","title":"Isaac","steam_appid":250900,"status":"community","nativeMac":{"available":false,"where":"Steam"}}"#)
        XCTAssertTrue(StoreMacBuild.leads(entry: nil, installedOnMac: true, arch: .native))
        XCTAssertTrue(StoreMacBuild.leads(entry: nil, installedOnMac: true, arch: nil))
        XCTAssertFalse(StoreMacBuild.leads(entry: isaac, installedOnMac: true, arch: .native), "the row outranks the install")
        XCTAssertFalse(StoreMacBuild.leads(entry: nil, installedOnMac: true, arch: .only32Bit))
        XCTAssertFalse(StoreMacBuild.leads(entry: nil, installedOnMac: false, arch: .native))
    }
}
