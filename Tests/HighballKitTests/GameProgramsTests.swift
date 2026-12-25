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
    }

    /// An Unreal starter keeps its game four levels down, past the guess's first search, so the
    /// guess was the starter before and still is: nothing changes for these games.
    func testAnUnrealStarterIsAsBefore() throws {
        try file("Game.exe", size: 200)
        try file("Game/Binaries/Win64/Game-Win64-Shipping.exe", size: 9000)
        let guess = PEIcon.bestExecutable(in: dir)
        XCTAssertEqual(guess?.lastPathComponent, "Game.exe")
        XCTAssertEqual(names(GamePrograms.programs(in: dir, launchExecutables: ["Game.exe"], guess: guess)), ["Game.exe"])
    }

    /// Steam's own data, with no Steam entries to go on, leaves the answer it always had.
    func testWithoutLaunchEntriesTheGuessStandsAlone() throws {
        try file("game.exe", size: 100)
        try file("tool.exe", size: 10)
        let guess = PEIcon.bestExecutable(in: dir)
        XCTAssertEqual(names(GamePrograms.programs(in: dir, launchExecutables: [], guess: guess)), ["game.exe"])
        XCTAssertEqual(GamePrograms.programs(in: dir, launchExecutables: [], guess: nil), [])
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

    /// The real Gaming environment on this Mac, read only: Steam's entries for the games installed
    /// there resolve to their programs, with the crash handlers beside them left out.
    func testTheRealGamingEnvironment() throws {
        let steam = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support/Highball/bottles/Gaming/drive_c/Program Files (x86)/Steam")
        let appinfo = steam.appending(path: "appcache/appinfo.vdf")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: appinfo.path), "no Gaming environment with Steam here")
        let expected: [(appid: Int, folder: String, programs: [String])] = [
            (319510, "Five Nights at Freddy's", ["FiveNightsatFreddys.exe"]),
            (4280860, "Warhammer Dark Omen", ["DarkOmen.exe", "dgVoodooCpl.exe"]),
            (3527290, "PEAK", ["PEAK.exe"]),
            (3314060, "The Sims Legacy Collection", ["Sims.exe"]),
        ]
        let apps = try SteamAppInfo.read(appinfo, only: Set(expected.map(\.appid)))
        var checked = 0
        for game in expected {
            let folder = steam.appending(path: "steamapps/common/\(game.folder)")
            guard FileManager.default.fileExists(atPath: folder.path), let app = apps[game.appid] else { continue }
            let programs = GamePrograms.programs(in: folder, launchExecutables: app.windowsLaunchExecutables, guess: PEIcon.bestExecutable(in: folder))
            XCTAssertEqual(names(programs), game.programs, game.folder)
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
