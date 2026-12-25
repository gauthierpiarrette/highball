import XCTest
@testable import HighballKit

/// The programs a per-program setting is written for (highball#963): what Steam starts, the
/// programs beside it, and the largest program as before, one per name.
final class GameProgramsTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "hb-programs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func file(_ path: String, size: Int = 10) throws {
        let url = dir.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: size).write(to: url)
    }

    private func names(_ urls: [URL]) -> [String] { urls.map(\.lastPathComponent) }

    /// What AppState gives a Steam game's box: the programs it writes and the ones it reads.
    private func box(_ folder: URL, launch: [String]) -> (write: [URL], read: [URL]) {
        let guess = PEIcon.bestExecutable(in: folder)
        let write = GamePrograms.programs(in: folder, launchExecutables: launch, guess: guess)
        return (write, GamePrograms.statePrograms(write, guess: guess))
    }

    /// An environment's values, by program name, in user.reg's own form, changed the way
    /// DisplayModeEmulation.set changes them: on for every program of the game and for the mode
    /// list's builder, off for every program of the game, and off for the builder once no other
    /// program has the value (DisplayModeEmulation.othersOn).
    private struct Registry {
        var on: [String] = []
        var text: String {
            on.map { "[Software\\\\Wine\\\\AppDefaults\\\\\($0)\\\\X11 Driver] 1798000000\n\"EmulateModeset\"=\"y\"\n" }.joined(separator: "\n")
        }
        func state(_ programs: [URL]) -> DisplayModeEmulation.State {
            DisplayModeEmulation.state(userReg: text, executableNames: programs.map(\.lastPathComponent))
        }
        mutating func turnOn(_ programs: [URL]) {
            for name in programs.map(\.lastPathComponent) + [DisplayModeEmulation.listBuilder]
            where !on.contains(where: { $0.lowercased() == name.lowercased() }) { on.append(name) }
        }
        mutating func turnOff(_ programs: [URL]) {
            let names = Set(programs.map { $0.lastPathComponent.lowercased() })
            on.removeAll { names.contains($0.lowercased()) }
            if !DisplayModeEmulation.othersOn(userReg: text, except: programs.map(\.lastPathComponent)) {
                on.removeAll { $0.lowercased() == DisplayModeEmulation.listBuilder }
            }
        }
    }

    /// Bannerlord on Steam: Steam starts the launcher, the launcher starts Bannerlord.exe beside
    /// it, and the Digital Companion DLC's program in the same install folder outweighed both, so
    /// the box wrote the companion alone. Where the companion sits in the folder is not known
    /// here; anywhere the search reaches, it won.
    func testBannerlordGetsTheLauncherAndTheGameBesideIt() throws {
        try file("Mount & Blade II Bannerlord - Digital Companion.exe", size: 9000)
        try file("bin/Win64_Shipping_Client/TaleWorlds.MountAndBlade.Launcher.exe", size: 300)
        try file("bin/Win64_Shipping_Client/Bannerlord.exe", size: 500)
        try file("bin/Win64_Shipping_Client/Bannerlord.Native.exe", size: 400)
        try file("bin/Win64_Shipping_Client/CrashUploader.exe", size: 800)     // made up: a crash handler
        try file("bin/Win64_Shipping_Client/._Bannerlord.exe", size: 4)       // a Mac's AppleDouble copy
        try file("bin/Win64_Shipping_Client/TaleWorlds.Native.dll", size: 5000)
        let guess = PEIcon.bestExecutable(in: dir)
        XCTAssertEqual(guess?.lastPathComponent, "Mount & Blade II Bannerlord - Digital Companion.exe", "the guess the box used to write")

        let programs = GamePrograms.programs(in: dir, launchExecutables: ["bin\\Win64_Shipping_Client\\TaleWorlds.MountAndBlade.Launcher.exe"], guess: guess)
        XCTAssertEqual(names(programs), ["TaleWorlds.MountAndBlade.Launcher.exe", "Bannerlord.exe", "Bannerlord.Native.exe",
                                         "Mount & Blade II Bannerlord - Digital Companion.exe"],
                       "what Steam starts first, then the programs beside it, then the old guess")
        XCTAssertTrue(programs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// A small starter at the top of the folder whose game sits lower down (a made-up layout):
    /// the guess still finds the game, so both are covered.
    func testAStarterAtTheTopKeepsTheLargeProgramUnderIt() throws {
        try file("Start.exe", size: 200)
        try file("bin/x64/Game.exe", size: 9000)
        try file("bin/x64/CrashReporter.exe", size: 9500)
        let programs = GamePrograms.programs(in: dir, launchExecutables: ["Start.exe"], guess: PEIcon.bestExecutable(in: dir))
        XCTAssertEqual(names(programs), ["Start.exe", "Game.exe"])
        XCTAssertEqual(names(GamePrograms.statePrograms(programs, guess: PEIcon.bestExecutable(in: dir))), ["Start.exe", "Game.exe"])
    }

    /// An Unreal starter keeps its game four levels down, past the guess's first search, so the
    /// guess was the starter before and still is: nothing changes for these games.
    func testAnUnrealStarterIsAsBefore() throws {
        try file("Game.exe", size: 200)
        try file("Game/Binaries/Win64/Game-Win64-Shipping.exe", size: 9000)
        let guess = PEIcon.bestExecutable(in: dir)
        XCTAssertEqual(guess?.lastPathComponent, "Game.exe")
        XCTAssertEqual(names(GamePrograms.programs(in: dir, launchExecutables: ["Game.exe"], guess: guess)), ["Game.exe"])
        XCTAssertEqual(names(box(dir, launch: ["Game.exe"]).read), ["Game.exe"])
    }

    /// Steam's own data, with no Steam entries to go on, leaves the answer it always had.
    func testWithoutLaunchEntriesTheGuessStandsAlone() throws {
        try file("game.exe", size: 100)
        try file("tool.exe", size: 10)
        let guess = PEIcon.bestExecutable(in: dir)
        XCTAssertEqual(names(GamePrograms.programs(in: dir, launchExecutables: [], guess: guess)), ["game.exe"])
        XCTAssertEqual(GamePrograms.programs(in: dir, launchExecutables: [], guess: nil), [])
        // The box reads that one program too, as for Epic, GOG and pins, which have no entries.
        XCTAssertEqual(names(box(dir, launch: []).read), ["game.exe"])
        XCTAssertEqual(GamePrograms.statePrograms([], guess: nil), [])
    }

    /// Steam writes Windows paths: either separator, any letter case, sometimes a leading ".\".
    /// Anything that is not a program inside the folder is no answer, and the guess stands.
    func testLaunchEntriesAreFoundAsWindowsWouldAndNothingOutsideCounts() throws {
        try file("PRG_ENG/DarkOmen.exe", size: 100)
        try file("PRG_ENG/dgVoodooCpl.exe", size: 50)
        XCTAssertEqual(GamePrograms.resolve("PRG_ENG/DarkOmen.exe", in: dir)?.lastPathComponent, "DarkOmen.exe")
        XCTAssertEqual(GamePrograms.resolve(".\\prg_eng\\DARKOMEN.EXE", in: dir)?.lastPathComponent.lowercased(), "darkomen.exe")
        for outside in ["..\\Other\\Other.exe", "C:\\windows\\explorer.exe", "PRG_ENG\\start.bat", "PRG_ENG\\Missing.exe", "PRG_ENG", ""] {
            XCTAssertNil(GamePrograms.resolve(outside, in: dir), outside)
        }
        let guess = dir.appending(path: "PRG_ENG/DarkOmen.exe")
        XCTAssertEqual(names(GamePrograms.programs(in: dir, launchExecutables: ["C:\\windows\\explorer.exe", "launch.bat"], guess: guess)), ["DarkOmen.exe"])
        XCTAssertEqual(names(GamePrograms.programs(in: dir, launchExecutables: ["PRG_ENG/DarkOmen.exe", "PRG_ENG/dgVoodooCpl.exe", "PRG_ENG\\darkomen.exe"], guess: guess)),
                       ["DarkOmen.exe", "dgVoodooCpl.exe"], "one program per name, as Wine's settings go by name")
    }

    /// Fallout: New Vegas: Steam starts FalloutNVLauncher.exe (api.steamcmd.net 22380, its one
    /// launch entry), and the game, FalloutNV.exe, sits beside it as the largest program, the one
    /// the old switch wrote alone. Set up that way the game reads partly on, not off, and the box
    /// then turns both on and off together.
    func testFalloutNewVegasSetUpBeforeReadsPartlyOn() throws {
        try file("FalloutNV.exe", size: 9000)
        try file("FalloutNVLauncher.exe", size: 300)
        let game = box(dir, launch: ["FalloutNVLauncher.exe"])
        XCTAssertEqual(names(game.write), ["FalloutNVLauncher.exe", "FalloutNV.exe"])
        XCTAssertEqual(names(game.read), ["FalloutNVLauncher.exe", "FalloutNV.exe"])
        var reg = Registry(on: ["FalloutNV.exe", "explorer.exe"])
        XCTAssertEqual(reg.state(game.read), .mixed, "what the old switch left")
        reg.turnOn(game.write)
        XCTAssertEqual(reg.state(game.read), .on)
        reg.turnOff(game.write)
        XCTAssertEqual(reg.state(game.read), .off)
        XCTAssertEqual(reg.on, [], "the mode list's builder goes with the last game")
    }

    /// Elden Ring and Armored Core VI: Steam starts Game/start_protected_game.exe for both
    /// (api.steamcmd.net 1245620 and 1888160, entry 0), Easy Anti-Cheat's starter, with the game
    /// beside it, and Wine's settings go by name, so one game's box writes the other's starter
    /// too. The starter alone never reads as on: Armored Core VI reads partly on once Elden Ring
    /// is turned on, and Elden Ring, whose own program keeps the value, reads partly on, not off,
    /// once Armored Core VI is turned off.
    func testEldenRingAndArmoredCoreVIShareTheirStarter() throws {
        try file("ELDEN RING/Game/start_protected_game.exe", size: 300)
        try file("ELDEN RING/Game/eldenring.exe", size: 9000)
        try file("ELDEN RING/Game/EasyAntiCheat/EasyAntiCheat_EOS_Setup.exe", size: 9500)
        try file("ARMORED CORE VI FIRES OF RUBICON/Game/start_protected_game.exe", size: 300)
        try file("ARMORED CORE VI FIRES OF RUBICON/Game/armoredcore6.exe", size: 9000)
        let er = box(dir.appending(path: "ELDEN RING"), launch: ["Game/start_protected_game.exe", "ArtbookOST/ELDEN RING Digital Artbook & Soundtrack.exe",
                                                               "AdvGuide/ELDEN RING Adventure Guide.exe"])
        let ac = box(dir.appending(path: "ARMORED CORE VI FIRES OF RUBICON"), launch: ["Game/start_protected_game.exe", "ArtbookOST/ACVI_FOR Digital Artbook and Soundtrack.exe",
                                                                                     "Game/FNR_Release_Steam_d3d12.exe"])
        XCTAssertEqual(names(er.write), ["start_protected_game.exe", "eldenring.exe"])
        XCTAssertEqual(names(er.read), ["start_protected_game.exe", "eldenring.exe"])
        XCTAssertEqual(names(ac.read), ["start_protected_game.exe", "armoredcore6.exe"])

        var reg = Registry()
        reg.turnOn(er.write)
        XCTAssertEqual(reg.state(er.read), .on)
        XCTAssertEqual(reg.state(ac.read), .mixed, "Elden Ring's starter is not Armored Core VI")
        reg.turnOn(ac.write)
        XCTAssertEqual(reg.state(ac.read), .on)
        reg.turnOff(ac.write)
        XCTAssertEqual(reg.state(ac.read), .off)
        XCTAssertEqual(reg.state(er.read), .mixed, "eldenring.exe keeps it")
        XCTAssertTrue(reg.on.contains("explorer.exe"), "the mode list's builder stays for Elden Ring")
        XCTAssertEqual(Registry(on: ["eldenring.exe", "explorer.exe"]).state(er.read), .mixed, "what the old switch left")
    }

    /// Bannerlord: what the old switch left, the Digital Companion with the mode list's builder,
    /// reads partly on, never on, wherever the companion sits, at the top of the folder or beside
    /// the launcher (where it sits is not known here), since the launcher and Bannerlord.exe
    /// never had it (highball#963). Checking the box then covers them all.
    func testBannerlordSetUpBeforeReadsPartlyOnWhereverTheCompanionSits() throws {
        for (game, companion) in [("top", "Mount & Blade II Bannerlord - Digital Companion.exe"),
                                  ("beside", "bin/Win64_Shipping_Client/Mount & Blade II Bannerlord - Digital Companion.exe")] {
            try file("\(game)/\(companion)", size: 9000)
            try file("\(game)/bin/Win64_Shipping_Client/TaleWorlds.MountAndBlade.Launcher.exe", size: 300)
            try file("\(game)/bin/Win64_Shipping_Client/Bannerlord.exe", size: 500)
            // api.steamcmd.net 261550: entry 1 for Windows; entry 2, Bannerlord.Native.exe, is Linux's.
            let bannerlord = box(dir.appending(path: game), launch: ["bin/Win64_Shipping_Client/TaleWorlds.MountAndBlade.Launcher.exe"])
            XCTAssertEqual(names(bannerlord.read), ["TaleWorlds.MountAndBlade.Launcher.exe", "Mount & Blade II Bannerlord - Digital Companion.exe"], game)
            var reg = Registry(on: ["Mount & Blade II Bannerlord - Digital Companion.exe", "explorer.exe"])
            XCTAssertEqual(reg.state(bannerlord.read), .mixed, game)
            reg.turnOn(bannerlord.write)
            XCTAssertEqual(reg.state(bannerlord.read), .on, game)
            XCTAssertTrue(reg.on.contains("Bannerlord.exe"), game)
        }
    }

    /// Warhammer: Dark Omen, set up before on DarkOmen.exe, still reads as on beside the dgVoodoo
    /// control panel Steam also lists, which never had it. Turning it off clears both and keeps
    /// the value of explorer.exe, which builds Wine's list of display modes, while another game
    /// has the value (Five Nights at Freddy's, as in this Mac's Gaming environment).
    func testDarkOmenSetUpBeforeReadsOnAndKeepsTheListBuilderForAnotherGame() throws {
        try file("PRG_ENG/DarkOmen.exe", size: 100)
        try file("PRG_ENG/dgVoodooCpl.exe", size: 50)
        let darkOmen = box(dir, launch: ["PRG_ENG/DarkOmen.exe", "PRG_ENG/dgVoodooCpl.exe"])
        XCTAssertEqual(names(darkOmen.write), ["DarkOmen.exe", "dgVoodooCpl.exe"])
        XCTAssertEqual(names(darkOmen.read), ["DarkOmen.exe"])
        var reg = Registry(on: ["DarkOmen.exe", "explorer.exe", "FiveNightsatFreddys.exe"])
        XCTAssertEqual(reg.state(darkOmen.read), .on)
        reg.turnOff(darkOmen.write)
        XCTAssertEqual(reg.state(darkOmen.read), .off)
        XCTAssertEqual(reg.on, ["explorer.exe", "FiveNightsatFreddys.exe"])
        reg.turnOn(darkOmen.write)
        XCTAssertEqual(reg.on, ["explorer.exe", "FiveNightsatFreddys.exe", "DarkOmen.exe", "dgVoodooCpl.exe"])
    }

    /// Half-Life 2: Steam starts hl2.exe (api.steamcmd.net 220, entries 0, 3 and 5 for Windows),
    /// and the largest program, which the old switch wrote, is bin/elementviewer.exe, a Source
    /// SDK tool (this Mac's Gaming environment). Both are read, so neither alone reads as on.
    func testHalfLife2ReadsTheGameAndTheToolTheOldSwitchWrote() throws {
        try file("hl2.exe", size: 100)
        try file("bin/elementviewer.exe", size: 3200)
        let hl2 = box(dir, launch: ["hl2.exe", "hl2.exe", "hl2.exe"])
        XCTAssertEqual(names(hl2.write), ["hl2.exe", "elementviewer.exe"])
        XCTAssertEqual(names(hl2.read), ["hl2.exe", "elementviewer.exe"])
        XCTAssertEqual(Registry(on: ["elementviewer.exe", "explorer.exe"]).state(hl2.read), .mixed, "what the old switch left")
        XCTAssertEqual(Registry(on: ["hl2.exe"]).state(hl2.read), .mixed, "a value set by hand for the game alone")
        var reg = Registry()
        reg.turnOn(hl2.write)
        XCTAssertEqual(reg.state(hl2.read), .on)
    }

    /// The database's recipes that write the value write the program Steam starts, which is also
    /// the largest, so those games read as on from the recipe alone, as before: Five Nights at
    /// Freddy's (319510), Five Nights at Freddy's 2 (332800) and Alice: Madness Returns (19680,
    /// Binaries\Win32\AliceMadnessReturns.exe, the program the old switch wrote, which fixed the
    /// game for its reporter in highball-db#429). FNAF 2 having no larger program is assumed.
    func testTheRecipesThatWriteTheValueStillReadOn() throws {
        let games: [(folder: String, launch: String, recipe: String)] = [
            ("Five Nights at Freddy's", "FiveNightsatFreddys.exe", "FiveNightsatFreddys.exe"),
            ("Five Nights at Freddy's 2", "FiveNightsatFreddys2.exe", "FiveNightsatFreddys2.exe"),
            ("Alice Madness Returns", "Binaries\\Win32\\AliceMadnessReturns.exe", "AliceMadnessReturns.exe"),
        ]
        for game in games {
            try file("\(game.folder)/\(game.launch.replacingOccurrences(of: "\\", with: "/"))", size: 9000)
            let programs = box(dir.appending(path: game.folder), launch: [game.launch])
            XCTAssertEqual(names(programs.read), [game.recipe], game.folder)
            XCTAssertEqual(Registry(on: [game.recipe]).state(programs.read), .on, game.folder)
        }
    }

    /// The real Gaming environment on this Mac, read only: Steam's entries for the games installed
    /// there resolve to their programs, with the crash handlers beside them left out.
    func testTheRealGamingEnvironment() throws {
        let steam = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support/Highball/bottles/Gaming/drive_c/Program Files (x86)/Steam")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: steam.appending(path: "appcache/appinfo.vdf").path)
                          || !SteamAppInfo.shardFiles(steamRoot: steam).isEmpty, "no Gaming environment with Steam here")
        let expected: [(appid: Int, folder: String, programs: [String], read: [String])] = [
            (319510, "Five Nights at Freddy's", ["FiveNightsatFreddys.exe"], ["FiveNightsatFreddys.exe"]),
            (4280860, "Warhammer Dark Omen", ["DarkOmen.exe", "dgVoodooCpl.exe"], ["DarkOmen.exe"]),
            (3527290, "PEAK", ["PEAK.exe"], ["PEAK.exe"]),
            (3314060, "The Sims Legacy Collection", ["Sims.exe"], ["Sims.exe"]),
            (220, "Half-Life 2", ["hl2.exe", "elementviewer.exe"], ["hl2.exe", "elementviewer.exe"]),
        ]
        let apps = try SteamAppInfo.read(steamRoot: steam, only: Set(expected.map(\.appid)))
        var checked = 0
        for game in expected {
            let folder = steam.appending(path: "steamapps/common/\(game.folder)")
            guard FileManager.default.fileExists(atPath: folder.path), let app = apps[game.appid] else { continue }
            let guess = PEIcon.bestExecutable(in: folder)
            let programs = GamePrograms.programs(in: folder, launchExecutables: app.windowsLaunchExecutables, guess: guess)
            XCTAssertEqual(names(programs), game.programs, game.folder)
            XCTAssertEqual(names(GamePrograms.statePrograms(programs, guess: guess)), game.read, game.folder)
            checked += 1
        }
        try XCTSkipIf(checked == 0, "none of the games is installed there")
    }

    /// Steam's client of December 2026 keeps its app database in shards (highball#951), and the
    /// launch entries come through them as through appinfo.vdf: Steam for Mac's shards on this
    /// Mac, read only, list the Windows programs of the games it knows.
    func testTheShardsOnThisMacCarryTheWindowsPrograms() throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support/Steam")
        try XCTSkipIf(SteamAppInfo.shardFiles(steamRoot: root).isEmpty, "no sharded Steam here")
        let apps = try SteamAppInfo.read(steamRoot: root)
        let withPrograms = apps.values.filter { !$0.windowsLaunchExecutables.isEmpty }
        XCTAssertGreaterThan(withPrograms.count, 0)
        XCTAssertTrue(withPrograms.allSatisfy { $0.windowsLaunchExecutables.allSatisfy { !$0.isEmpty } })
    }
}
