import XCTest
@testable import HighballKit

/// A row must be found for a copy from any store (#63: an Epic copy of Guardians of the Galaxy
/// matched nothing, so Play never asked for D3DMetal and DXMT refused the DirectX 12 game), and
/// an Epic install whose folder is gone must not show as installed.
final class GameDBMatchTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "hb-gamedb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        {"id": "marvels-guardians-of-the-galaxy", "title": "Marvel's Guardians of the Galaxy™", "steam_appid": 1088850,
         "epic_app_name": "63a665088eb1480298f1e57943b225d8", "status": "community", "renderer": "d3dmetal"}
        """.write(to: dir.appending(path: "gotg.json"), atomically: true, encoding: .utf8)
        try """
        {"id": "epic-only", "title": "Epic Only Game", "status": "community", "renderer": "dxmt"}
        """.write(to: dir.appending(path: "epic-only.json"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func item(source: LibrarySource, title: String, steam: Int? = nil, epic: String? = nil) -> HighballKit.LibraryItem {
        HighballKit.LibraryItem(source: source, id: "t:\(title)", title: title, bottleName: "Games", installed: true, steamAppID: steam, epicAppName: epic)
    }

    func testSteamIDStillWinsAndRowsWithoutOneAreIndexed() {
        let db = GameDB(directories: [dir])
        XCTAssertEqual(db[1088850]?.id, "marvels-guardians-of-the-galaxy")
        XCTAssertEqual(db.entry(for: item(source: .steam, title: "anything", steam: 1088850))?.id, "marvels-guardians-of-the-galaxy")
        XCTAssertEqual(db.byTitle.count, 2, "a row with no Steam id is still a row")
    }

    func testEpicCopyMatchesByAppNameThenByTitle() {
        let db = GameDB(directories: [dir])
        XCTAssertEqual(db.entry(for: item(source: .epic, title: "Whatever Epic Calls It", epic: "63a665088eb1480298f1e57943b225d8"))?.id,
                       "marvels-guardians-of-the-galaxy", "the app name is exact")
        XCTAssertEqual(db.entry(for: item(source: .epic, title: "Marvels Guardians Of The Galaxy", epic: "unknown"))?.id,
                       "marvels-guardians-of-the-galaxy", "punctuation and case do not separate the same title")
        XCTAssertEqual(db.entry(for: item(source: .epic, title: "Epic Only Game", epic: "x"))?.renderer, .dxmt)
        XCTAssertNil(db.entry(for: item(source: .pin, title: "Notepad++")), "a program the database does not know")
        XCTAssertNil(db.entry(for: item(source: .epic, title: "Guardians of the Galaxy", epic: "y")), "exact after normalizing, never fuzzy")
    }

    /// An Epic launch finds the row its tile finds: by app name, then by title. At 3849c98 epicPlay looked the app name
    /// up alone, so a row naming no Epic app (most of them) gave the launch no fix variables and no launch arguments
    /// (the review of 0.10.33).
    func testAnEpicLaunchFindsTheRowItsTileFinds() {
        let db = GameDB(directories: [dir])
        XCTAssertNil(db.byEpicAppName["5a2b0a4d"], "the app name alone finds nothing")
        XCTAssertEqual(db.entry(forEpicApp: "5a2b0a4d", title: "Epic Only Game")?.id, "epic-only")
        XCTAssertEqual(db.entry(forEpicApp: "63a665088eb1480298f1e57943b225d8", title: "Epic Only Game")?.id,
                       "marvels-guardians-of-the-galaxy", "the app name comes before the title")
        XCTAssertNil(db.entry(forEpicApp: "x", title: "Unknown"))
        let tile = item(source: .epic, title: "Epic Only Game", epic: "5a2b0a4d")
        XCTAssertEqual(db.entry(forEpicApp: "5a2b0a4d", title: "Epic Only Game")?.id, db.entry(for: tile)?.id)
    }

    /// What epicPlay adds to Legendary's launch for a row found by title: the variables its fix scoped to it in this
    /// environment, the row's launch arguments, then the player's. At 3849c98 such a launch got none of the row's
    /// (Hogwarts Legacy from Epic lost ROSETTA_ADVERTISE_AVX, the review of 0.10.33).
    func testAnEpicLaunchCarriesTheTitleMatchedRowsVariablesAndArguments() throws {
        try """
        {"id": "hogwarts-legacy", "title": "Hogwarts Legacy", "status": "community", "launchArgs": ["-dx11"]}
        """.write(to: dir.appending(path: "hogwarts.json"), atomically: true, encoding: .utf8)
        let db = GameDB(directories: [dir])
        var settings = BottleSettings(name: "Gaming", engineID: "e")
        settings.gameEnvironment["hogwarts-legacy"] = ["ROSETTA_ADVERTISE_AVX": "1"]
        settings.gameEnvironment["epic-only"] = ["OTHER": "1"]
        let extras = db.epicLaunchExtras(app: "fa4240e57a3c46b39f169041b7811293", title: "Hogwarts Legacy", settings: settings,
                                         playerArguments: ["-skipintro"])
        XCTAssertEqual(extras.row?.id, "hogwarts-legacy")
        XCTAssertEqual(extras.environment, ["ROSETTA_ADVERTISE_AVX": "1"], "this game's variables, no other game's")
        XCTAssertEqual(extras.arguments, ["-dx11", "-skipintro"], "the row's arguments, then the player's")
        let unknown = db.epicLaunchExtras(app: "x", title: "Unknown", settings: settings, playerArguments: ["-a"])
        XCTAssertNil(unknown.row)
        XCTAssertEqual(unknown.environment, [:])
        XCTAssertEqual(unknown.arguments, ["-a"], "the player's arguments without a row")
    }

    func testNormalizedTitle() {
        XCTAssertEqual(GameDB.normalizedTitle("Marvel's Guardians of the Galaxy™"), "marvels guardians of the galaxy")
        XCTAssertEqual(GameDB.normalizedTitle("  Portal   2 "), "portal 2")
        XCTAssertEqual(GameDB.normalizedTitle("Marvel’s Guardians of the Galaxy"), GameDB.normalizedTitle("Marvel's Guardians of the Galaxy"), "straight and curly apostrophes agree")
    }

    func testInstallMapKeepsOnlyFoldersStillOnDisk() throws {
        let present = dir.appending(path: "Games/Present")
        try FileManager.default.createDirectory(at: present, withIntermediateDirectories: true)
        let games = [
            EpicStore.InstalledGame(app_name: "present", install_path: present.path),
            EpicStore.InstalledGame(app_name: "gone", install_path: dir.appending(path: "Games/Gone").path),
            EpicStore.InstalledGame(app_name: "pathless", install_path: nil),
        ]
        XCTAssertEqual(EpicStore.installMap(games), ["present": present.path])
    }
}
