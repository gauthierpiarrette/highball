import XCTest
@testable import HighballKit

/// highball-db#983 (Highball 0.10.25): Play asked about Forza Horizon 6's preview route, the player took it, the engine
/// ask's New environment made an environment on the arm64 line and carried the game into it, and the next Play still
/// ran the game in the old environment. The ask from the game page's Other route then offered the new environment and
/// that time it worked. AppState.createEnvironment recorded no home for the game, which useEnvironment did
/// (highball#537), so the tile kept the environment the game was last played in. Both now go through
/// LibraryStore.makeHome, which these tests hold together with the library's side of the chain.
final class RouteSwitchHomeTests: XCTestCase {
    private let appid = 2483190
    private var id: String { "steam:\(appid)" }
    private let oldEngine = "x64-crossover26.3-r18"
    private let routeEngine = "arm64-kk-wine11.18-r3"

    private func bottle(_ name: String, engine: String) -> Bottle {
        Bottle(url: URL(fileURLWithPath: "/tmp/hb-route-home-tests/bottles/\(name)"),
               settings: BottleSettings(name: name, engineID: engine))
    }
    /// The copy in the old environment and its clone in the new one (SteamGameCarryOver) read the same.
    private func gameCopy(lastPlayed: Date? = nil) -> SteamGame {
        SteamGame(appid: appid, name: "Forza Horizon 6", installdir: "Forza Horizon 6", sizeOnDisk: 10, stateFlags: 4, lastPlayed: lastPlayed)
    }
    private func temporaryStore() -> (LibraryStore, () -> Void) {
        let home = FileManager.default.temporaryDirectory.appending(path: "hb-route-home-\(UUID().uuidString)")
        return (LibraryStore(paths: HighballPaths(home: home)), { try? FileManager.default.removeItem(at: home) })
    }
    /// The shape of Forza Horizon 6's recipe as 0.10.25 bundled it (highball-db 84c4e32): D3DMetal 4 on Rosetta, and a
    /// preview route on the native arm64 KosmicKrisp line.
    private func recipe() throws -> Recipe {
        let json = #"""
        {"id":"forza-horizon-6","kind":"game","title":"Forza Horizon 6","requires":["steam"],
         "renderer":"d3dmetal","engine":"x64-crossover26.3-r18",
         "steps":[{"type":"environment","name":"D3DM_VENDOR_ID","value":"0x10de"}],
         "previewRoute":{"engine":"arm64-kk-wine11.18-r3","renderer":"vkd3d",
           "steps":[{"type":"environment","name":"HB_FEX_MAPJIT","value":"1"}]}}
        """#
        return try JSONDecoder().decode(Recipe.self, from: Data(json.utf8))
    }
    private func manifest(_ id: String, arch: String) throws -> EngineManifest {
        let json: [String: Any] = ["id": id, "displayName": id, "arch": arch, "minMacOS": "26.5", "components": [String: Any]()]
        return try JSONDecoder().decode(EngineManifest.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// What createEnvironment left behind before the fix: the game in both environments, the play record still on the old one. The
    /// tile, the game page and Play all take the item's bottleName, so the next Play goes to the old environment, where
    /// the recipe is the base one and Play finds nothing to ask (the route ask was recorded when it was raised).
    func testWithoutAHomeRecordTheLibraryKeepsTheGameInTheOldEnvironment() throws {
        let old = bottle("Forza Horizon 6", engine: oldEngine)
        let new = bottle("Forza Horizon 6 2", engine: routeEngine)
        let both = [old.name: [gameCopy()], new.name: [gameCopy()]]
        let played = [id: LibraryStore.PlayRecord(lastPlayedAt: Date(), bottle: old.name)]
        let item = try XCTUnwrap(LibraryIndex.build(bottles: [old, new], steamByBottle: both, epicOwned: [], epicInstalls: [:],
                                                    plays: played).first { $0.id == id })
        XCTAssertEqual(item.bottleName, old.name, "the environment it was last played in keeps the tile")
        XCTAssertEqual(item.otherBottles, [new.name], "the new environment is only an Also installed in row")
        let there = try recipe().routed(onEngine: old.settings.engineID)
        XCTAssertFalse(there.isPreviewRoute, "the old environment goes by the base recipe, not the route the player chose")
        XCTAssertEqual(there.engine, oldEngine)

        // A game never played through Highball fares no better here: with these names and no default environment the
        // name order puts the old one first.
        let unplayed = LibraryIndex.build(bottles: [old, new], steamByBottle: both, epicOwned: [], epicInstalls: [:])
        XCTAssertEqual(unplayed.first { $0.id == id }?.bottleName, old.name)
    }

    /// The fix (highball-db#983): the environment the player chose for the game becomes its home, the one New
    /// environment made as much as one the ask found (useEnvironment, highball#537). The tile, the game page and Play
    /// follow it there, onto the route, and the date stays the one the game was last played on.
    func testChoosingTheNewEnvironmentMakesItTheHome() throws {
        let (store, cleanup) = temporaryStore(); defer { cleanup() }
        let lastPlayed = Date(timeIntervalSince1970: 1_793_000_000)
        store.recordPlay(id: id, bottle: "Forza Horizon 6", date: lastPlayed)
        // The record's own date wins over an older one the library shows, and over now.
        let record = store.makeHome(id: id, bottle: "Forza Horizon 6 2", shownLastPlayed: lastPlayed - 86_400, now: lastPlayed + 86_400)
        XCTAssertEqual(record, LibraryStore.PlayRecord(lastPlayedAt: lastPlayed, bottle: "Forza Horizon 6 2"), "choosing is not playing")
        XCTAssertEqual(store.load()[id], record, "written to library.json, which refresh() reads back")

        let old = bottle("Forza Horizon 6", engine: oldEngine)
        let new = bottle("Forza Horizon 6 2", engine: routeEngine)
        let item = try XCTUnwrap(LibraryIndex.build(bottles: [old, new], steamByBottle: [old.name: [gameCopy()], new.name: [gameCopy()]],
                                                    epicOwned: [], epicInstalls: [:], plays: store.load()).first { $0.id == id })
        XCTAssertEqual(item.bottleName, new.name, "the next Play goes to the environment the player chose")
        XCTAssertEqual(item.otherBottles, [old.name])
        XCTAssertEqual(item.lastPlayed, lastPlayed)
        let there = try recipe().routed(onEngine: new.settings.engineID)
        XCTAssertTrue(there.isPreviewRoute)
        XCTAssertEqual(there.engine, routeEngine)
    }

    /// A game Steam played but Highball never did has no record: the date Steam keeps, which the page shows as Last
    /// played, is the one recorded, so the move changes neither the page nor the Home row's order.
    func testAGameWithoutARecordKeepsTheDateTheLibraryShows() throws {
        let (store, cleanup) = temporaryStore(); defer { cleanup() }
        let steamPlayed = Date(timeIntervalSince1970: 1_792_000_000)
        let old = bottle("Forza Horizon 6", engine: oldEngine)
        let new = bottle("Forza Horizon 6 2", engine: routeEngine)
        let both = [old.name: [gameCopy(lastPlayed: steamPlayed)], new.name: [gameCopy(lastPlayed: steamPlayed)]]
        let before = try XCTUnwrap(LibraryIndex.build(bottles: [old, new], steamByBottle: both, epicOwned: [], epicInstalls: [:])
            .first { $0.id == id })
        XCTAssertEqual(before.bottleName, old.name)

        store.makeHome(id: id, bottle: new.name, shownLastPlayed: before.lastPlayed, now: steamPlayed + 86_400)
        XCTAssertEqual(store.load()[id], LibraryStore.PlayRecord(lastPlayedAt: steamPlayed, bottle: new.name))
        let after = try XCTUnwrap(LibraryIndex.build(bottles: [old, new], steamByBottle: both, epicOwned: [], epicInstalls: [:],
                                                     plays: store.load()).first { $0.id == id })
        XCTAssertEqual(after.bottleName, new.name)
        XCTAssertEqual(after.lastPlayed, before.lastPlayed)
    }

    /// A game with no date anywhere gets the moment of the choice, since a record needs one (useEnvironment did the
    /// same before this helper).
    func testAGameWithNoDateAtAllGetsTheMomentOfTheChoice() {
        let (store, cleanup) = temporaryStore(); defer { cleanup() }
        let now = Date(timeIntervalSince1970: 1_794_000_000)
        let record = store.makeHome(id: id, bottle: "Forza Horizon 6 2", shownLastPlayed: nil, now: now)
        XCTAssertEqual(record, LibraryStore.PlayRecord(lastPlayedAt: now, bottle: "Forza Horizon 6 2"))
        XCTAssertEqual(store.load()[id], record)
    }

    /// The clone refused: the new environment holds no copy yet, so the old copy keeps the tile (the library ignores
    /// a home with nothing in it), and once the new environment's Steam installs the game the tile follows it there.
    func testAHomeWithoutACopyWaitsForTheNewSteam() throws {
        let (store, cleanup) = temporaryStore(); defer { cleanup() }
        let old = bottle("Forza Horizon 6", engine: oldEngine)
        let new = bottle("Forza Horizon 6 2", engine: routeEngine)
        store.recordPlay(id: id, bottle: old.name, date: Date(timeIntervalSince1970: 1_793_000_000))
        store.makeHome(id: id, bottle: new.name)
        let waiting = LibraryIndex.build(bottles: [old, new], steamByBottle: [old.name: [gameCopy()]], epicOwned: [], epicInstalls: [:],
                                         plays: store.load()).first { $0.id == id }
        XCTAssertEqual(waiting?.bottleName, old.name)
        XCTAssertEqual(waiting?.installed, true)
        let installed = LibraryIndex.build(bottles: [old, new], steamByBottle: [old.name: [gameCopy()], new.name: [gameCopy()]],
                                           epicOwned: [], epicInstalls: [:], plays: store.load()).first { $0.id == id }
        XCTAssertEqual(installed?.bottleName, new.name)
    }

    /// The game's own choices in library.json (graphics mode, launch arguments, display, hidden mark) stay as they were.
    func testMakingAHomeKeepsTheGamesOtherChoices() {
        let (store, cleanup) = temporaryStore(); defer { cleanup() }
        store.setRendererOverride(.dxmt, for: id)
        store.setLaunchArguments(["-windowed"], for: id)
        store.setDisplay("37D8832A-2D66-02CA-B9F7-8F30A301B230", for: id)
        store.setHidden(true, for: "steam:1")
        store.recordPlay(id: "steam:1", bottle: "Steam", date: Date(timeIntervalSince1970: 1_790_000_000))
        store.makeHome(id: id, bottle: "Forza Horizon 6 2")
        XCTAssertEqual(store.rendererOverrides(), [id: .dxmt])
        XCTAssertEqual(store.launchArguments(), [id: ["-windowed"]])
        XCTAssertEqual(store.displayChoices(), [id: "37D8832A-2D66-02CA-B9F7-8F30A301B230"])
        XCTAssertEqual(store.hiddenIDs(), ["steam:1"])
        XCTAssertEqual(store.load()["steam:1"], LibraryStore.PlayRecord(lastPlayedAt: Date(timeIntervalSince1970: 1_790_000_000), bottle: "Steam"))
    }

    /// Why the second try worked: the ask the game page's Other route raises finds the new environment, which already
    /// satisfies the route and holds the game, so it offers Use '<environment>' (useEnvironment, which records the home)
    /// before New environment.
    func testTheSecondAskOffersTheNewEnvironment() throws {
        let route = try XCTUnwrap(try recipe().route)
        let r3 = try manifest(routeEngine, arch: "arm64")
        let rosetta = try manifest(oldEngine, arch: "x86_64")
        XCTAssertNil(route.engineToOffer(current: r3, known: [r3, rosetta], macOS: "27.2"), "the new environment fits the route")
        XCTAssertNotNil(route.engineToOffer(current: rosetta, known: [r3, rosetta], macOS: "27.2"), "the old one does not")
        let best = EnvironmentFit.best([.init(name: "Forza Horizon 6 2", holdsGame: true, hasFix: true)])
        XCTAssertEqual(best?.name, "Forza Horizon 6 2")
    }
}
