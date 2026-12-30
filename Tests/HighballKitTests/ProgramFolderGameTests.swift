import XCTest
@testable import HighballKit

/// A game's launcher or exe started on its own, with Run a Windows program, gets the variables Play
/// gives the game whose folder holds it (highball#371). The Battle.net copy of a game played only
/// when the player typed its fix's variables into the run, since the program had no row of its own.
final class ProgramFolderGameTests: XCTestCase {
    private let games = URL(fileURLWithPath: "/Users/x/Library/Application Support/Highball/bottles/Games/drive_c/Program Files (x86)",
                            isDirectory: true)
    private var d2r: URL { games.appending(path: "Diablo II Resurrected", directoryHint: .isDirectory) }
    private var folders: [(folder: URL, gameID: String)] {
        [(d2r, "diablo-ii-resurrected"),
         (games.appending(path: "Overwatch", directoryHint: .isDirectory), "overwatch-2")]
    }

    func testTheGamesExeAndLauncherGetItsRow() {
        XCTAssertEqual(LibraryIndex.game(holding: d2r.appending(path: "D2R.exe"), among: folders), "diablo-ii-resurrected")
        XCTAssertEqual(LibraryIndex.game(holding: d2r.appending(path: "Diablo II Resurrected Launcher.exe"), among: folders),
                       "diablo-ii-resurrected")
        XCTAssertEqual(LibraryIndex.game(holding: d2r.appending(path: "_retail_/x64/D2R.exe"), among: folders),
                       "diablo-ii-resurrected", "a program deeper in the game's folder is still the game's")
    }

    func testASiblingFolderStartingWithTheSameNameIsAnotherFolder() {
        let old = games.appending(path: "Diablo II Resurrected Old/D2R.exe")
        XCTAssertNil(LibraryIndex.game(holding: old, among: folders), "\"Diablo II Resurrected\" does not hold \"Diablo II Resurrected Old\"")
        let trailing = [(folder: URL(fileURLWithPath: d2r.path + "/"), gameID: "diablo-ii-resurrected")]
        XCTAssertNil(LibraryIndex.game(holding: old, among: trailing), "nor when its folder is written with a slash at the end")
        XCTAssertEqual(LibraryIndex.game(holding: d2r.appending(path: "D2R.exe"), among: trailing), "diablo-ii-resurrected")
    }

    func testCaseIsIgnoredAsOnTheMacsDisks() {
        let shouted = URL(fileURLWithPath: games.path.uppercased()).appending(path: "DIABLO II RESURRECTED/d2r.EXE")
        XCTAssertEqual(LibraryIndex.game(holding: shouted, among: folders), "diablo-ii-resurrected")
    }

    func testTheDeepestFolderWins() {
        let nested: [(folder: URL, gameID: String)] = [
            (d2r.appending(path: "Mods/Big Mod", directoryHint: .isDirectory), "big-mod"),
            (games, "a-whole-folder-game"),
            (d2r, "diablo-ii-resurrected"),
        ]
        XCTAssertEqual(LibraryIndex.game(holding: d2r.appending(path: "D2R.exe"), among: nested), "diablo-ii-resurrected")
        XCTAssertEqual(LibraryIndex.game(holding: d2r.appending(path: "Mods/Big Mod/BigMod.exe"), among: nested), "big-mod")
        XCTAssertEqual(LibraryIndex.game(holding: games.appending(path: "Other/x.exe"), among: nested), "a-whole-folder-game")
    }

    func testNothingHoldingItGivesNoGame() {
        XCTAssertNil(LibraryIndex.game(holding: URL(fileURLWithPath: "/Users/x/Downloads/setup.exe"), among: folders))
        XCTAssertNil(LibraryIndex.game(holding: games.appending(path: "Steam/steam.exe"), among: folders))
        XCTAssertNil(LibraryIndex.game(holding: d2r.appending(path: "D2R.exe"), among: []), "no games, no row")
    }

    /// Two editions installed in one folder: nothing tells which one the program belongs to.
    func testTwoGamesSharingTheFolderLeaveTheProgramAlone() {
        let shared = [(folder: d2r, gameID: "edition-one"), (folder: d2r, gameID: "edition-two")]
        XCTAssertNil(LibraryIndex.game(holding: d2r.appending(path: "D2R.exe"), among: shared))
        let twice = [(folder: d2r, gameID: "diablo-ii-resurrected"), (folder: d2r, gameID: "diablo-ii-resurrected")]
        XCTAssertEqual(LibraryIndex.game(holding: d2r.appending(path: "D2R.exe"), among: twice), "diablo-ii-resurrected",
                       "the same game listed twice is still that game")
    }

    /// A game folder on another disk, reached through a link in the environment, holds the program
    /// whichever of the two paths each side names.
    func testLinksAreResolved() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: "hb-programfolder-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let real = tmp.appending(path: "Disk/Diablo II Resurrected", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: real.appending(path: "D2R.exe").path, contents: Data())
        let programFiles = tmp.appending(path: "drive_c/Program Files (x86)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: programFiles, withIntermediateDirectories: true)
        let link = programFiles.appending(path: "Diablo II Resurrected", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        XCTAssertEqual(LibraryIndex.game(holding: real.appending(path: "D2R.exe"), among: [(link, "diablo-ii-resurrected")]),
                       "diablo-ii-resurrected", "the folder named through the link")
        XCTAssertEqual(LibraryIndex.game(holding: link.appending(path: "D2R.exe"), among: [(real, "diablo-ii-resurrected")]),
                       "diablo-ii-resurrected", "the program named through the link")
        let old = tmp.appending(path: "Disk/Diablo II Resurrected Old", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        XCTAssertNil(LibraryIndex.game(holding: old.appending(path: "D2R.exe"), among: [(link, "diablo-ii-resurrected")]))
    }

    /// A program the library matches to a row keeps that row: the folders are not even looked at.
    func testAProgramWithItsOwnRowKeepsIt() {
        let own = LibraryIndex.gameForVariables(ownRow: "its-own-row", program: d2r.appending(path: "D2R.exe")) {
            XCTFail("the folders are read only for a program without a row")
            return self.folders
        }
        XCTAssertEqual(own, "its-own-row")
        XCTAssertEqual(LibraryIndex.gameForVariables(ownRow: nil, program: d2r.appending(path: "D2R.exe")) { self.folders },
                       "diablo-ii-resurrected", "without one, the game whose folder holds it")
        XCTAssertNil(LibraryIndex.gameForVariables(ownRow: nil, program: URL(fileURLWithPath: "/Users/x/Downloads/setup.exe")) { self.folders })
    }

    /// What reaches the launch: the folder game's variables, with the program's own winning.
    func testTheProgramGetsTheGamesVariablesWithItsOwnWinning() {
        var settings = BottleSettings(name: "Games", engineID: "e")
        settings.gameEnvironment["diablo-ii-resurrected"] = ["HB_FIBER_MIRROR": "0", "SOME_PATH": "/fix"]
        let pin = Pin(name: "D2R", path: "Program Files (x86)/Diablo II Resurrected/D2R.exe", environment: ["SOME_PATH": "/mine"])
        let id = LibraryIndex.gameForVariables(ownRow: nil, program: d2r.appending(path: "D2R.exe")) { self.folders }
        let env = pin.environment(withGame: settings.environment(forGame: id))
        XCTAssertEqual(env["HB_FIBER_MIRROR"], "0")
        XCTAssertEqual(env["SOME_PATH"], "/mine")
    }
}
