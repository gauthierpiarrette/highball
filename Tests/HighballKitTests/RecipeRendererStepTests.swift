import XCTest
@testable import HighballKit

/// A recipe's renderer step and its top-level renderer follow one rule for an explicit mode (#29), and the notes say
/// what happened. Found 2026-12-25 with Drunken Goddess Reflux's recipe (a top-level D3DMetal and a D3DMetal step) on
/// Wine 11 r36: over a DXVK set by hand it noted "Kept this bottle's renderer (dxvk)" and then set D3DMetal, still
/// marked as the player's choice, and with Apple's licence not accepted it noted that DXMT was kept and set D3DMetal.
/// The step's mode now waits for the player to go back to Automatic (BottleSettings.heldBackRenderer).
final class RecipeRendererStepTests: EnglishCopyTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "hb-recipe-mode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var repo: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The bundled r36 manifest on an engine folder with the renderers in `ships`; `accepted` puts Apple's licence on record.
    private func r36(ships: [String] = ["dxmt", "dxvk", "d9vk", "d3dmetal"], accepted: Bool) throws -> InstalledEngine {
        var m = try EngineManifest.load(from: repo.appending(path: "spike/engines/x64-crossover26.3-r36.json"))
        m.acceptedLicenses = accepted ? [EngineManifest.gatedRenderers["d3dmetal"]!] : nil
        let engineRoot = root.appending(path: "engine-\(UUID().uuidString)")
        for name in ships {
            try FileManager.default.createDirectory(at: engineRoot.appending(path: "frameworks/renderer/\(name)/wine"), withIntermediateDirectories: true)
        }
        return InstalledEngine(manifest: m, root: engineRoot)
    }

    /// The shape of highball-db's recipes/games/drunken-goddess-reflux.json (and Diablo II: Resurrected's).
    private func goddess() throws -> Recipe {
        try JSONDecoder.highball.decode(Recipe.self, from: Data("""
        {"id": "drunken-goddess-reflux", "kind": "game", "title": "Drunken Goddess Reflux", "requires": ["steam"],
         "engine": "x64-crossover26.3-r36", "renderer": "d3dmetal",
         "steps": [{"type": "renderer", "renderer": "d3dmetal"},
                   {"type": "environment", "name": "HB_MF_SYSMEM_VIDEO", "value": "1"},
                   {"type": "note", "text": "The recipe's own note."}],
         "knownIssues": [], "lastVerified": null}
        """.utf8))
    }

    /// Applies `recipe` to a new environment on `engine` and returns the notes and the environment as saved.
    private func apply(_ recipe: Recipe, on engine: InstalledEngine, renderer: Renderer, explicit: Bool) async throws -> (notes: [String], saved: Bottle) {
        let dir = root.appending(path: "bottle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var settings = BottleSettings(name: "t", engineID: engine.id)
        settings.renderer = renderer
        settings.rendererExplicit = explicit
        return try await apply(recipe, on: engine, to: Bottle(url: dir, settings: settings))
    }

    /// Applies `recipe` to `bottle` as it is, for a second recipe over the first's result.
    private func apply(_ recipe: Recipe, on engine: InstalledEngine, to bottle: Bottle) async throws -> (notes: [String], saved: Bottle) {
        var runner = RecipeRunner(engine: engine, bottle: bottle)
        let notes = try await runner.apply(recipe)
        return (notes, try Bottle.load(bottle.url))
    }

    /// The mode a launch of a game with no per-game mode, no program mode and `row` gets in `settings` (AppState.launch).
    private func launchMode(_ settings: BottleSettings, row: Renderer? = nil) -> Renderer {
        Renderer.choose(requested: settings.launchRenderer(for: nil), gameOverride: nil, row: row,
                        environmentExplicit: settings.rendererExplicit, pin: nil, environment: settings.renderer)
    }

    private func row(_ json: String) throws -> GameDBEntry {
        try JSONDecoder().decode(GameDBEntry.self, from: Data(json.utf8))
    }

    private func held(_ current: String, _ wanted: String) -> String {
        "Kept this bottle's own renderer (\(current)). The recipe asks for \(wanted), and the bottle gets it if its graphics mode is set back to Automatic."
    }

    func testARendererStepKeepsAModeThePlayerSet() async throws {
        let (notes, saved) = try await apply(try goddess(), on: try r36(accepted: true), renderer: .dxvk, explicit: true)
        XCTAssertEqual(saved.settings.renderer, .dxvk, "the environment page promises the player's mode stays")
        XCTAssertTrue(saved.settings.rendererExplicit)
        XCTAssertEqual(saved.settings.heldBackRenderer, .d3dmetal)
        XCTAssertEqual(notes, [held("dxvk", "d3dmetal"), "The recipe's own note."], "one note, and it is true")
        XCTAssertEqual(launchMode(saved.settings), .dxvk)
        // The rest of the recipe still applies.
        XCTAssertEqual(saved.settings.gameEnvironment["drunken-goddess-reflux"], ["HB_MF_SYSMEM_VIDEO": "1"])
        XCTAssertEqual(saved.settings.recipes, ["drunken-goddess-reflux"])
    }

    /// Play applies a recipe once, so the step's mode has to reach the environment when the player gives the mode back:
    /// Automatic (the Graphics mode picker) brings it, as the step would have set it at the apply.
    func testAutomaticBringsTheModeTheStepAskedFor() async throws {
        var (_, saved) = try await apply(try goddess(), on: try r36(accepted: true), renderer: .dxvk, explicit: true)
        saved.settings.useAutomaticRenderer()
        XCTAssertEqual(saved.settings.renderer, .d3dmetal)
        XCTAssertFalse(saved.settings.rendererExplicit)
        XCTAssertNil(saved.settings.heldBackRenderer)
        XCTAssertEqual(launchMode(saved.settings), .d3dmetal, "no row: the environment's mode, now the fix's")
        // Nothing held: Automatic keeps the environment's mode, as before.
        var plain = BottleSettings(name: "p", engineID: "x64-crossover26.3-r36")
        plain.renderer = .dxvk
        plain.rendererExplicit = true
        plain.useAutomaticRenderer()
        XCTAssertEqual(plain.renderer, .dxvk)
        XCTAssertFalse(plain.rendererExplicit)
        // Saved as the picker saves it, the record is gone.
        try saved.save()
        XCTAssertNil(try Bottle.load(saved.url).settings.heldBackRenderer)
    }

    /// The player's mode is why it stays, so the note does not send the player to accept Apple's licence, which would
    /// change nothing while that mode stands. Back on Automatic the launch is D3DMetal and Play asks for the licence.
    func testAnExplicitModeWithoutTheLicenceGivesThePlayersModeAsTheReason() async throws {
        let engine = try r36(accepted: false)
        let (notes, saved) = try await apply(try goddess(), on: engine, renderer: .dxmt, explicit: true)
        XCTAssertEqual(saved.settings.renderer, .dxmt)
        XCTAssertTrue(saved.settings.rendererExplicit)
        XCTAssertEqual(notes, [held("dxmt", "d3dmetal"), "The recipe's own note."])
        XCTAssertEqual(try Bottle.load(saved.url).settings.heldBackRenderer, .d3dmetal, "kept on disk")
        var automatic = saved.settings
        automatic.useAutomaticRenderer()
        XCTAssertEqual(launchMode(automatic).availability(in: engine), .needsLicence("apple-gptk-license-2023-08-17"), "Play's licence ask")
        // A recipe with no renderer step says the same, where it named the licence before.
        let topLevel = Recipe(id: "top", kind: .game, title: "Top", renderer: .d3dmetal, steps: [])
        let alone = try await apply(topLevel, on: engine, renderer: .dxmt, explicit: true)
        XCTAssertEqual(alone.notes, ["Kept this bottle's renderer (dxmt); the recipe suggests d3dmetal."])
        XCTAssertNil(alone.saved.settings.heldBackRenderer, "a recipe's renderer is a default, and Automatic leaves it as before")
    }

    /// Without Apple's licence the step still sets D3DMetal, so Play asks for the licence before the launch, and the
    /// note says so instead of claiming the environment kept DXMT. This checks the environment as the apply saves it and
    /// the mode a launch reads from it. That Play's silent apply comes before the mode and licence check is
    /// AppState.play's order (apply, refresh, then launch, which checks), which no test here can reach: HighballApp has
    /// no test target. The I3 report did not reproduce against that order at ac23a5d or at main ddb7a91.
    func testWithoutTheLicenceTheStepSetsTheModeAndSaysSo() async throws {
        let engine = try r36(accepted: false)
        let (notes, saved) = try await apply(try goddess(), on: engine, renderer: .dxmt, explicit: false)
        XCTAssertEqual(saved.settings.renderer, .d3dmetal)
        XCTAssertFalse(saved.settings.rendererExplicit, "a recipe's mode never becomes the player's")
        XCTAssertNil(saved.settings.heldBackRenderer)
        XCTAssertEqual(notes, [
            "Set this bottle's renderer to d3dmetal as the recipe asks. D3DMetal is in engine x64-crossover26.3-r36, but Apple's licence has not been accepted for that engine. Accept it in the environment's settings (Graphics → Review licence…), or choose another graphics mode.",
            "The recipe's own note.",
        ])
        XCTAssertEqual(launchMode(saved.settings), .d3dmetal)
        XCTAssertEqual(launchMode(saved.settings).availability(in: engine), .needsLicence("apple-gptk-license-2023-08-17"), "Play's licence ask")
    }

    func testWithTheLicenceTheModeIsSetWithoutANote() async throws {
        let (notes, saved) = try await apply(try goddess(), on: try r36(accepted: true), renderer: .dxmt, explicit: false)
        XCTAssertEqual(saved.settings.renderer, .d3dmetal)
        XCTAssertFalse(saved.settings.rendererExplicit)
        XCTAssertEqual(notes, ["The recipe's own note."])
    }

    /// An engine with no D3DMetal at all: the step sets it as before and a launch falls back, so the note says the mode
    /// was set and why it cannot run, not that the environment kept its own.
    func testOnAnEngineWithoutTheModeTheNoteSaysItWasSet() async throws {
        let engine = try r36(ships: ["dxmt", "dxvk", "d9vk"], accepted: true)
        let (notes, saved) = try await apply(try goddess(), on: engine, renderer: .dxmt, explicit: false)
        XCTAssertEqual(saved.settings.renderer, .d3dmetal)
        XCTAssertEqual(notes, [
            "Set this bottle's renderer to d3dmetal as the recipe asks. Engine x64-crossover26.3-r36 has no D3DMetal. Switch the environment to an engine that has it (its settings → Advanced → Engine), or choose another graphics mode.",
            "The recipe's own note.",
        ])
    }

    /// Steps that set the mode leave the last one's, so the one held back is the last one's too, and it is noted once.
    func testTheStepsLastModeIsTheOneHeldAndNotedOnce() async throws {
        let engine = try r36(accepted: true)
        let twice = Recipe(id: "two", kind: .game, title: "Two", steps: [.renderer(.d3dmetal), .renderer(.d3dmetal)])
        let first = try await apply(twice, on: engine, renderer: .dxvk, explicit: true)
        XCTAssertEqual(first.saved.settings.renderer, .dxvk)
        XCTAssertEqual(first.saved.settings.heldBackRenderer, .d3dmetal)
        XCTAssertEqual(first.notes, [held("dxvk", "d3dmetal")])
        // Ending on the player's own mode holds nothing back and says nothing.
        let back = Recipe(id: "back", kind: .game, title: "Back", steps: [.renderer(.d3dmetal), .renderer(.dxvk)])
        let none = try await apply(back, on: engine, renderer: .dxvk, explicit: true)
        XCTAssertNil(none.saved.settings.heldBackRenderer)
        XCTAssertEqual(none.notes, [])
        // A later recipe's step replaces what an earlier one left, as a later step set the mode before.
        let later = try await apply(back, on: engine, to: first.saved)
        XCTAssertNil(later.saved.settings.heldBackRenderer)
        let dxmt = Recipe(id: "dxmt", kind: .game, title: "DXMT", steps: [.renderer(.dxmt)])
        let other = try await apply(dxmt, on: engine, to: first.saved)
        XCTAssertEqual(other.saved.settings.heldBackRenderer, .dxmt)
        XCTAssertEqual(other.notes, [held("dxvk", "dxmt")])
    }

    /// A recipe with only a top-level renderer (Steam's suggests DXMT) keeps its notes as before.
    func testATopLevelRendererAloneIsUnchanged() async throws {
        let recipe = Recipe(id: "launcher", kind: .launcher, title: "Launcher", renderer: .dxmt, steps: [])
        let explicit = try await apply(recipe, on: try r36(accepted: true), renderer: .dxvk, explicit: true)
        XCTAssertEqual(explicit.saved.settings.renderer, .dxvk)
        XCTAssertEqual(explicit.notes, ["Kept this bottle's renderer (dxvk); the recipe suggests dxmt."])
        let lacking = try await apply(recipe, on: try r36(ships: ["dxvk"], accepted: true), renderer: .dxvk, explicit: false)
        XCTAssertEqual(lacking.saved.settings.renderer, .dxvk)
        XCTAssertEqual(lacking.notes, ["Kept this bottle's renderer (dxvk); the recipe suggests dxmt, which engine x64-crossover26.3-r36 does not have."])
        let lackingExplicit = try await apply(recipe, on: try r36(ships: ["dxvk"], accepted: true), renderer: .dxvk, explicit: true)
        XCTAssertEqual(lackingExplicit.notes, lacking.notes)
        let plain = try await apply(recipe, on: try r36(accepted: true), renderer: .dxvk, explicit: false)
        XCTAssertEqual(plain.saved.settings.renderer, .dxmt)
        XCTAssertEqual(plain.notes, [])
        let gated = Recipe(id: "gated", kind: .launcher, title: "Gated", renderer: .d3dmetal, steps: [])
        let unlicensed = try await apply(gated, on: try r36(accepted: false), renderer: .dxvk, explicit: false)
        XCTAssertEqual(unlicensed.saved.settings.renderer, .dxvk)
        XCTAssertEqual(unlicensed.notes, ["Kept this bottle's renderer (dxvk); the recipe suggests d3dmetal: D3DMetal is in engine x64-crossover26.3-r36, but Apple's licence has not been accepted for that engine. Accept it in the environment's settings (Graphics → Review licence…), or choose another graphics mode."])
    }

    /// A route makes its mode the environment's own, after which its own renderer steps still apply, also when the
    /// environment was explicit before (an earlier apply of the route, or a mode set by hand), as the game page promises
    /// for a route (GameDetailView passes explicit false for one).
    func testARoutesRendererStepStillApplies() async throws {
        let recipe = try JSONDecoder.highball.decode(Recipe.self, from: Data("""
        {"id": "one", "kind": "game", "title": "One", "steps": [],
         "previewRoute": {"engine": "x64-crossover26.3-r36", "renderer": "vkd3d", "steps": [{"type": "renderer", "renderer": "dxvk"}]}}
        """.utf8)).routed(onEngine: "x64-crossover26.3-r36")
        XCTAssertTrue(recipe.isPreviewRoute)
        let engine = try r36(ships: ["dxmt", "dxvk", "d9vk", "d3dmetal", "vkd3d"], accepted: true)
        for explicit in [false, true] {
            let (notes, saved) = try await apply(recipe, on: engine, renderer: .dxmt, explicit: explicit)
            XCTAssertEqual(saved.settings.renderer, .dxvk, "explicit \(explicit)")
            XCTAssertTrue(saved.settings.rendererExplicit)
            XCTAssertNil(saved.settings.heldBackRenderer)
            XCTAssertEqual(notes, [], "no note that the bottle kept its mode, since the step set another: explicit \(explicit)")
            let again = try await apply(recipe, on: engine, to: saved)
            XCTAssertEqual(again.saved.settings.renderer, .dxvk)
            XCTAssertEqual(again.notes, [])
        }
        let page = GamePageCopy.willDo(nil, recipe: recipe, applied: false, bottleRenderer: .vkd3d, explicit: false, osMajor: 27).map(\.text)
        XCTAssertTrue(page.contains("Switch the environment's graphics mode to DXVK (Vulkan on Metal)"), "\(page)")
    }

    /// The game page lists what Play applies, so on an environment whose mode the player set it says once which mode
    /// the game gets, names the fix's when nothing else does, and promises no switch.
    func testThePagePlanDoesNotPromiseASwitchOverAnExplicitMode() throws {
        let recipe = try goddess()
        let ownSteps = ["Set HB_MF_SYSMEM_VIDEO for this game", "The recipe's own note."]
        XCTAssertEqual(GamePageCopy.willDo(nil, recipe: recipe, applied: false, bottleRenderer: .dxvk, explicit: true, osMajor: 27).map(\.text),
                       ["Use DXVK (Vulkan on Metal), your environment's setting. The fix asks for Apple's DirectX 12 support, and an environment's own setting wins"] + ownSteps)
        // A row that asks for a mode already says the environment's wins: no second line for the fix's.
        let diablo = try row(#"{"id":"diablo-ii-resurrected","title":"Diablo II: Resurrected","steam_appid":2536520,"status":"community","renderer":"d3dmetal"}"#)
        XCTAssertEqual(GamePageCopy.willDo(diablo, recipe: recipe, applied: false, bottleRenderer: .dxvk, explicit: true, osMajor: 27).map(\.text),
                       ["Use DXVK (Vulkan on Metal), your environment's setting. The database asks for Apple's DirectX 12 support, and an environment's own setting wins"] + ownSteps)
        // A program that only has Direct3D 12 plays on a mode that has it, and nothing says the environment's wins.
        let direct3D12 = GamePageCopy.willDo(diablo, recipe: recipe, applied: false, bottleRenderer: .dxvk, explicit: true,
                                             needsDirect3D12: true, osMajor: 27).map(\.text)
        XCTAssertEqual(direct3D12, ["Use Apple's DirectX 12 support for this game: it only has DirectX 12, which DXVK (Vulkan on Metal), your environment's setting, does not have. The environment keeps DXVK (Vulkan on Metal) for everything else"] + ownSteps)
        // A mode for this game alone is the one it gets.
        XCTAssertEqual(GamePageCopy.willDo(nil, recipe: recipe, applied: true, bottleRenderer: .dxvk, explicit: true, gameOverride: .dxmt, osMajor: 27).map(\.text),
                       ["Use DXMT (DirectX 11 on Metal) for this game (set by you); the environment stays on DXVK (Vulkan on Metal)"] + ownSteps)
        // On Automatic, and over the same mode, it reads as before.
        let automatic = GamePageCopy.willDo(nil, recipe: recipe, applied: false, bottleRenderer: .dxvk, osMajor: 27).map(\.text)
        XCTAssertEqual(automatic, ["Use DXVK (Vulkan on Metal), the environment's setting; no verdict names a better one",
                                   "Switch the environment's graphics mode to Apple's DirectX 12 support"] + ownSteps)
        let same = GamePageCopy.willDo(nil, recipe: recipe, applied: false, bottleRenderer: .d3dmetal, explicit: true, osMajor: 27).map(\.text)
        XCTAssertEqual(same, ["Use Apple's DirectX 12 support, the environment's setting (set by you)",
                              "Switch the environment's graphics mode to Apple's DirectX 12 support"] + ownSteps)
    }
}
