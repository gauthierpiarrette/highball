import XCTest
@testable import HighballKit

/// The engine ask says "verified on" only for a recipe that records a run (lastVerified) on the engine it names, and
/// names the engine's revision, and what it adds, when the environment's engine is another revision of its line. Found
/// 2026-12-25 with Drunken Goddess Reflux's recipe: nobody had run it on r36, and a player on Wine 11.0 r34, r35 or r37
/// was told the game needs the Wine 11.0 engine.
final class EngineAskCopyTests: EnglishCopyTestCase {
    private var repo: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func manifest(_ id: String) throws -> EngineManifest {
        try EngineManifest.load(from: repo.appending(path: "spike/engines/\(id).json"))
    }

    private func goddess(verified: Bool = false) throws -> Recipe {
        try recipe(pin: "x64-crossover26.3-r36", verifiedOn: verified ? "x64-crossover26.3-r36" : nil)
    }

    /// Drunken Goddess Reflux's recipe with another pin, and a run recorded on `verifiedOn` (an engine field as the
    /// database writes it, the id first).
    private func recipe(pin: String, verifiedOn: String?) throws -> Recipe {
        var recipe = try JSONDecoder.highball.decode(Recipe.self, from: Data("""
        {"id": "drunken-goddess-reflux", "kind": "game", "title": "Drunken Goddess Reflux", "requires": ["steam"],
         "engine": "\(pin)", "renderer": "d3dmetal", "steps": [], "lastVerified": null}
        """.utf8))
        if let verifiedOn { recipe.lastVerified = Recipe.Verification(date: "2026-12-26", engine: verifiedOn, macos: "27.0", chip: "Apple M1 Pro", result: "works") }
        return recipe
    }

    /// Every arm of the engine and preview asks for `recipe`, with no revision named, in a fixed order.
    private func everyArm(_ recipe: Recipe) throws -> [String] {
        let r36 = try manifest("x64-crossover26.3-r36")
        let arm = try manifest("arm64-wine11.18-r6")
        return [
            GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 0, memoryMB: 65536),
            GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 1, memoryMB: 65536),
            GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 2, memoryMB: 65536),
            GamePageCopy.engineAsk(recipe: recipe, manifest: arm, installed: true, others: 0, canMove: false, memoryMB: 65536),
            GamePageCopy.engineAsk(recipe: recipe, manifest: arm, installed: true, others: 0, canMove: false, carriesGame: true, memoryMB: 65536),
            GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 0, canMove: false, memoryMB: 65536),
            GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 0, canMove: false, carriesGame: true, memoryMB: 65536),
            GamePageCopy.previewAsk(recipe: recipe, manifest: arm, memoryMB: 65536),
            GamePageCopy.previewAsk(recipe: recipe, manifest: r36, memoryMB: 65536),
        ]
    }

    func testAnUnverifiedRecipeIsSetUpForItsEngine() throws {
        let unverified = try goddess()
        let asks = try everyArm(unverified) + [
            GamePageCopy.previewMoveAsk(recipe: unverified, current: try manifest("arm64-wine11.18-r5"), manifest: try manifest("arm64-wine11.18-r6"), installed: true),
        ]
        XCTAssertEqual(asks, [
            "Drunken Goddess Reflux is set up for the Wine 11.0 engine, and this environment is not on it. Moving this environment switches it there and keeps everything installed. The Windows setup re-runs when needed, which takes a minute or two. A new environment starts empty, so the game has to be installed again.",
            "Drunken Goddess Reflux is set up for the Wine 11.0 engine, and this environment is not on it. A new environment leaves the other program installed here untouched and starts empty, so the game has to be installed again. Moving this environment switches it there and keeps everything installed, but the other program installed here would then run on that engine too, which suits some games and not others. The Windows setup re-runs when needed, which takes a minute or two.",
            "Drunken Goddess Reflux is set up for the Wine 11.0 engine, and this environment is not on it. A new environment leaves the 2 other programs installed here untouched and starts empty, so the game has to be installed again. Moving this environment switches it there and keeps everything installed, but the 2 other programs installed here would then run on that engine too, which suits some games and not others. The Windows setup re-runs when needed, which takes a minute or two.",
            "Drunken Goddess Reflux is set up for the Wine 11.18 native arm64 engine, which runs natively on Apple silicon. This environment's engine runs through Rosetta, so the environment cannot move to it. A new environment starts empty, and the game has to be installed again.",
            "Drunken Goddess Reflux is set up for the Wine 11.18 native arm64 engine, which runs natively on Apple silicon. This environment's engine runs through Rosetta, so the environment cannot move to it. A new environment gets a Steam of its own, and the game installed here comes along without a new download or extra disk space. This environment stays as it is.",
            "Drunken Goddess Reflux is set up for the Wine 11.0 engine, which runs through Rosetta. This environment's engine runs natively on Apple silicon, so the environment cannot move to it. A new environment starts empty, and the game has to be installed again.",
            "Drunken Goddess Reflux is set up for the Wine 11.0 engine, which runs through Rosetta. This environment's engine runs natively on Apple silicon, so the environment cannot move to it. A new environment gets a Steam of its own, and the game installed here comes along without a new download or extra disk space. This environment stays as it is.",
            "Drunken Goddess Reflux is set up for the Wine 11.18 native arm64 engine, which runs natively on Apple silicon and is still in preview. Its page lists the rough edges known so far. Highball offers that engine for this game, sets it up in an environment of its own, and leaves this one as it is.",
            "Drunken Goddess Reflux is set up for the Wine 11.0 engine, which is still in preview. Its page lists the rough edges known so far. Highball offers that engine for this game, sets it up in an environment of its own, and leaves this one as it is.",
            "Drunken Goddess Reflux is now set up for r6 of its preview engine, and this environment still runs r5. Moving the environment switches it there and keeps the game and everything else installed. The Windows setup re-runs, which takes a minute or two. Highball asks this once, and the environment's Engine setting can move it later.",
        ])
        for ask in asks { XCTAssertFalse(ask.contains(";"), ask) }
    }

    /// A recipe that records a run keeps the copy it had, key for key, so its translations still apply.
    func testAVerifiedRecipeKeepsItsCopy() throws {
        let verified = try goddess(verified: true)
        let asks = try everyArm(verified) + [
            GamePageCopy.previewMoveAsk(recipe: try recipe(pin: "arm64-wine11.18-r6", verifiedOn: "arm64-wine11.18-r6 (r5 with the SDL3 library name)"),
                                        current: try manifest("arm64-wine11.18-r5"), manifest: try manifest("arm64-wine11.18-r6"), installed: true),
        ]
        XCTAssertEqual(asks, [
            "Drunken Goddess Reflux is verified on the Wine 11.0 engine, and this environment is not on it. Moving this environment switches it there and keeps everything installed; the Windows setup re-runs when needed, a minute or two. A new environment starts empty, so the game has to be installed again.",
            "Drunken Goddess Reflux is verified on the Wine 11.0 engine, and this environment is not on it. A new environment keeps the other program installed here where they are and starts empty, so the game has to be installed again. Moving this environment switches it there and keeps everything installed, but the other program installed here then run on that engine too, which suits some games and not others; the Windows setup re-runs when needed, a minute or two.",
            "Drunken Goddess Reflux is verified on the Wine 11.0 engine, and this environment is not on it. A new environment keeps the 2 other programs installed here where they are and starts empty, so the game has to be installed again. Moving this environment switches it there and keeps everything installed, but the 2 other programs installed here then run on that engine too, which suits some games and not others; the Windows setup re-runs when needed, a minute or two.",
            "Drunken Goddess Reflux is verified on the Wine 11.18 native arm64 engine, which runs natively on Apple silicon. This environment's engine runs through Rosetta, so the environment cannot move to it. A new environment starts empty, and the game has to be installed again.",
            "Drunken Goddess Reflux is verified on the Wine 11.18 native arm64 engine, which runs natively on Apple silicon. This environment's engine runs through Rosetta, so the environment cannot move to it. A new environment gets a Steam of its own, and the game installed here comes along without a new download or extra disk space. This environment stays as it is.",
            "Drunken Goddess Reflux is verified on the Wine 11.0 engine, which runs through Rosetta. This environment's engine runs natively on Apple silicon, so the environment cannot move to it. A new environment starts empty, and the game has to be installed again.",
            "Drunken Goddess Reflux is verified on the Wine 11.0 engine, which runs through Rosetta. This environment's engine runs natively on Apple silicon, so the environment cannot move to it. A new environment gets a Steam of its own, and the game installed here comes along without a new download or extra disk space. This environment stays as it is.",
            "Drunken Goddess Reflux is verified on the Wine 11.18 native arm64 engine, which runs natively on Apple silicon and is still in preview: the game plays, with the rough edges its page lists. Highball offers that engine for this game, sets it up in an environment of its own, and leaves this one as it is.",
            "Drunken Goddess Reflux is verified on the Wine 11.0 engine, which is still in preview: the game plays, with the rough edges its page lists. Highball offers that engine for this game, sets it up in an environment of its own, and leaves this one as it is.",
            "Drunken Goddess Reflux is now verified on r6 of its preview engine, and this environment still runs r5. Moving the environment switches it there and keeps the game and everything else installed. The Windows setup re-runs, which takes a minute or two. Highball asks this once, and the environment's Engine setting can move it later.",
        ])
    }

    /// A new environment on the same architecture also brings the Steam game installed here along as a clone
    /// (AppState.createEnvironment), so every variant says so, as the other-architecture copy does. At 3849c98 all four
    /// said the game had to be installed again (the review of 0.10.33).
    func testASameArchitectureAskSaysTheGameComesAlong() throws {
        let r36 = try manifest("x64-crossover26.3-r36")
        for verified in [false, true] {
            let recipe = try goddess(verified: verified)
            let state = verified ? "verified on" : "set up for"
            let asks = [0, 1, 2].map { GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: $0, carriesGame: true, memoryMB: 65536) }
            XCTAssertEqual(asks, [
                "Drunken Goddess Reflux is \(state) the Wine 11.0 engine, and this environment is not on it. Moving this environment switches it there and keeps everything installed. The Windows setup re-runs when needed, which takes a minute or two. A new environment gets a Steam of its own, and the game installed here comes along without a new download or extra disk space.",
                "Drunken Goddess Reflux is \(state) the Wine 11.0 engine, and this environment is not on it. A new environment leaves the other program installed here untouched, and the game installed here comes along without a new download or extra disk space. Moving this environment switches it there and keeps everything installed, but the other program installed here would then run on that engine too, which suits some games and not others. The Windows setup re-runs when needed, which takes a minute or two.",
                "Drunken Goddess Reflux is \(state) the Wine 11.0 engine, and this environment is not on it. A new environment leaves the 2 other programs installed here untouched, and the game installed here comes along without a new download or extra disk space. Moving this environment switches it there and keeps everything installed, but the 2 other programs installed here would then run on that engine too, which suits some games and not others. The Windows setup re-runs when needed, which takes a minute or two.",
            ])
            for ask in asks { XCTAssertFalse(ask.contains(";"), ask) }
            // Without a carry-over each variant reads as before.
            XCTAssertTrue(GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 0, memoryMB: 65536)
                .hasSuffix("A new environment starts empty, so the game has to be installed again."))
            XCTAssertTrue(GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 2, memoryMB: 65536)
                .contains("starts empty, so the game has to be installed again."))
            // The download still comes with the move.
            let download = GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: false, others: 0, carriesGame: true, memoryMB: 65536)
            XCTAssertTrue(download.contains("switches it there, after a download of about "), download)
        }
    }

    /// The four carry-over variants have French and Chinese too.
    func testTheSameArchitectureCarryOverIsTranslated() throws {
        let r36 = try manifest("x64-crossover26.3-r36")
        let variants = { try [false, true].flatMap { verified in
            try [0, 2].map { GamePageCopy.engineAsk(recipe: try self.goddess(verified: verified), manifest: r36, installed: true, others: $0, carriesGame: true, memoryMB: 65536) }
        } }
        let english = try variants()
        for language in ["fr", "zh-Hans"] {
            var domain = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            let restore = domain
            domain["HighballLanguage"] = language
            UserDefaults.standard.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            defer { UserDefaults.standard.setVolatileDomain(restore, forName: UserDefaults.argumentDomain) }
            for (translated, en) in zip(try variants(), english) {
                XCTAssertNotEqual(translated, en, language)
                XCTAssertFalse(translated.contains("comes along"), translated)
            }
            // In French "le suit" after "l'autre programme installé ici" read as the game following that program.
            if language == "fr" {
                let one = GamePageCopy.engineAsk(recipe: try goddess(), manifest: r36, installed: true, others: 1, carriesGame: true, memoryMB: 65536)
                XCTAssertTrue(one.contains("le jeu installé ici passe dans le nouvel environnement"), one)
            }
        }
    }

    /// Every arm returns a key the Chinese dictionary has, verified or not: a key that lost a character falls back to
    /// English without a word, and Chinese players had these asks translated before.
    func testEveryArmIsTranslated() throws {
        let arms = try everyArm(goddess()) + everyArm(goddess(verified: true))
        let english = arms
        var saved = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        let restore = saved
        saved["HighballLanguage"] = "zh-Hans"
        UserDefaults.standard.setVolatileDomain(saved, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(restore, forName: UserDefaults.argumentDomain) }
        let chinese = try everyArm(goddess()) + everyArm(goddess(verified: true))
        for (zh, en) in zip(chinese, english) {
            XCTAssertNotEqual(zh, en)
            XCTAssertFalse(zh.contains(" engine"), zh)
        }
        let r35 = try manifest("x64-crossover26.3-r35")
        let difference = GamePageCopy.engineAsk(recipe: try goddess(), manifest: try manifest("x64-crossover26.3-r36"), installed: true, others: 0,
                                                memoryMB: 65536, current: r35)
        XCTAssertFalse(difference.contains("Unlike"), difference)
    }

    func testOnAnotherRevisionOfTheSameEngineTheAskNamesTheRevisionAndWhatDiffers() throws {
        let r36 = try manifest("x64-crossover26.3-r36")
        let recipe = try goddess()
        let known = try ["x64-crossover26.3-r34", "x64-crossover26.3-r35", "x64-crossover26.3-r36", "x64-crossover26.3-r37", "x64-sikarugir10.0_6-r28"].map(manifest)
        for (id, unlike) in [("x64-crossover26.3-r34", nil), ("x64-crossover26.3-r35", "r35"), ("x64-crossover26.3-r37", "r37")] {
            let current = try manifest(id)
            XCTAssertEqual(recipe.engineToOffer(current: current, known: known, macOS: "27.0")?.id, r36.id, "\(id) gets the ask")
            XCTAssertEqual(GamePageCopy.engineAskTitle(recipe: recipe, manifest: r36, current: current),
                           "Drunken Goddess Reflux needs the Wine 11.0 r36 engine")
            let ask = GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: false, others: 0, memoryMB: 65536, current: current)
            XCTAssertTrue(ask.hasPrefix("Drunken Goddess Reflux is set up for the Wine 11.0 r36 engine, and this environment is not on it."), ask)
            if let unlike {
                XCTAssertTrue(ask.hasSuffix(" Unlike this environment's \(unlike), r36 comes with D3DMetal 4.0 beta 3."), ask)
            } else {
                XCTAssertFalse(ask.contains("Unlike"), "r34 has D3DMetal 4.0 beta 3 too, only the revision differs: \(ask)")
            }
            // An environment that already fits names the engine it is on, here the one offered.
            let fit = GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 0, existing: ("Drunken Goddess Reflux", false),
                                             memoryMB: 65536, current: current, existingEngine: r36)
            XCTAssertTrue(fit.hasPrefix("'Drunken Goddess Reflux' is already on the Wine 11.0 r36 engine."), fit)
        }
        // Another engine name, or none known, reads as before.
        for current in [try manifest("x64-sikarugir10.0_6-r28"), nil] {
            XCTAssertEqual(GamePageCopy.engineAskTitle(recipe: recipe, manifest: r36, current: current), "Drunken Goddess Reflux needs the Wine 11.0 engine")
            let ask = GamePageCopy.engineAsk(recipe: recipe, manifest: r36, installed: true, others: 0, memoryMB: 65536, current: current)
            XCTAssertTrue(ask.hasPrefix("Drunken Goddess Reflux is set up for the Wine 11.0 engine,"), ask)
            XCTAssertFalse(ask.contains("Unlike"), ask)
        }
    }

    /// The offer is the newest revision that carries the pin, not the one the game ran on, so a run on the pin does not
    /// make the ask say "verified on" a later revision: Forza Horizon 6 (pin and run r18) from an environment on r35 is
    /// offered r36, and Red Dead Redemption 2 (r15) from one on r12 is offered r37.
    func testVerifiedOnlyOnTheRevisionThatRan() throws {
        let known = try (12...37).map { try manifest("x64-crossover26.3-r\($0)") }
        let forza = try recipe(pin: "x64-crossover26.3-r18", verifiedOn: "x64-crossover26.3-r18 (Wine 11 with patches 0017 to 0019, D3DMetal 4.0b2, the 2026-10-05 shim)")
        let r35 = try manifest("x64-crossover26.3-r35")
        let offer = try XCTUnwrap(forza.engineToOffer(current: r35, known: known, macOS: "27.0"))
        XCTAssertEqual(offer.id, "x64-crossover26.3-r36")
        let ask = GamePageCopy.engineAsk(recipe: forza, manifest: offer, installed: true, others: 0, memoryMB: 65536, current: r35)
        XCTAssertTrue(ask.hasPrefix("Drunken Goddess Reflux is set up for the Wine 11.0 r36 engine, and this environment is not on it."), ask)
        XCTAssertFalse(ask.contains("verified"), ask)
        let red = try recipe(pin: "x64-crossover26.3-r15", verifiedOn: "x64-crossover26.3-r15")
        let r12 = try manifest("x64-crossover26.3-r12")
        let redOffer = try XCTUnwrap(red.engineToOffer(current: r12, known: known, macOS: "27.0"))
        XCTAssertEqual(redOffer.id, "x64-crossover26.3-r37")
        XCTAssertTrue(GamePageCopy.engineAsk(recipe: red, manifest: redOffer, installed: true, others: 0, memoryMB: 65536, current: r12)
            .hasPrefix("Drunken Goddess Reflux is set up for the Wine 11.0 r37 engine,"))
        // A run on the revision named, and a short name with no revision in it, still read as verified.
        let onOffer = try recipe(pin: "x64-crossover26.3-r18", verifiedOn: "x64-crossover26.3-r36")
        XCTAssertTrue(GamePageCopy.engineAsk(recipe: onOffer, manifest: offer, installed: true, others: 0, memoryMB: 65536, current: r35)
            .hasPrefix("Drunken Goddess Reflux is verified on the Wine 11.0 r36 engine,"))
        XCTAssertTrue(GamePageCopy.engineAsk(recipe: forza, manifest: offer, installed: true, others: 0, memoryMB: 65536, current: try manifest("x64-sikarugir10.0_6-r28"))
            .hasPrefix("Drunken Goddess Reflux is verified on the Wine 11.0 engine,"))
        // The preview move names a revision too: a route verified on KosmicKrisp r3 is not "now verified" on r5.
        let route = try recipe(pin: "arm64-kk-wine11.18-r5", verifiedOn: "arm64-kk-wine11.18-r3")
        XCTAssertTrue(GamePageCopy.previewMoveAsk(recipe: route, current: try manifest("arm64-kk-wine11.18-r3"), manifest: try manifest("arm64-kk-wine11.18-r5"), installed: true)
            .hasPrefix("Drunken Goddess Reflux is now set up for r5 of its preview engine, and this environment still runs r3."))
    }

    /// An environment that already fits can be on any revision that carries the pin, so its sentence and the title
    /// name the one it is on, not the one offered: Red Dead Redemption 2 from r12, offered r37, with 'Games' on r20.
    func testAnEnvironmentThatFitsIsNamedByItsOwnEngine() throws {
        let red = try recipe(pin: "x64-crossover26.3-r15", verifiedOn: "x64-crossover26.3-r15")
        let r12 = try manifest("x64-crossover26.3-r12"), r20 = try manifest("x64-crossover26.3-r20"), r37 = try manifest("x64-crossover26.3-r37")
        XCTAssertEqual(GamePageCopy.engineAskTitle(recipe: red, manifest: r37, current: r12, existing: r20),
                       "Drunken Goddess Reflux needs the Wine 11.0 r20 engine")
        XCTAssertEqual(GamePageCopy.engineAsk(recipe: red, manifest: r37, installed: true, others: 0, existing: ("Games", false), memoryMB: 65536,
                                              current: r12, existingEngine: r20),
                       "'Games' is already on the Wine 11.0 r20 engine. Using it installs the game there, with what it needs, and this environment stays as it is.")
        XCTAssertEqual(GamePageCopy.engineAsk(recipe: red, manifest: r37, installed: true, others: 0, existing: ("Games", true), memoryMB: 65536,
                                              current: r12, existingEngine: r20),
                       "'Games' is already on the Wine 11.0 r20 engine and has the game installed, so it plays there. This environment stays as it is.")
        XCTAssertEqual(GamePageCopy.engineAsk(recipe: red, manifest: r37, installed: true, others: 0, existing: ("Games", false), carriesGame: true,
                                              memoryMB: 65536, current: r12, existingEngine: r20),
                       "'Games' is already on the Wine 11.0 r20 engine. Using it brings the game installed here along, without a new download or extra disk space, adds what it needs, and this environment stays as it is.")
        // Its engine unknown, the line's short name, never a revision it may not be on.
        XCTAssertTrue(GamePageCopy.engineAsk(recipe: red, manifest: r37, installed: true, others: 0, existing: ("Games", false), memoryMB: 65536, current: r12)
            .hasPrefix("'Games' is already on the Wine 11.0 engine."))
    }

    func testEngineNamesTellTwoLinesOfOneNameApart() throws {
        let kk = try manifest("arm64-kk-wine11.18-r5")
        XCTAssertEqual(GamePageCopy.engineName(kk, besides: try manifest("arm64-wine11.18-r5")), kk.displayName,
                       "same name and revision: the full name")
        XCTAssertEqual(GamePageCopy.engineName(kk, besides: try manifest("arm64-wine11.18-r6")), "Wine 11.18 native arm64 (preview, KosmicKrisp) r5",
                       "another line by the same name is not an older revision of the player's own")
        XCTAssertEqual(GamePageCopy.engineName(kk, besides: try manifest("arm64-kk-wine11.18-r3")), "Wine 11.18 native arm64 r5")
        XCTAssertEqual(GamePageCopy.engineName(kk, besides: try manifest("x64-crossover26.3-r36")), "Wine 11.18 native arm64")
        XCTAssertNil(GamePageCopy.engineDifference(kk, besides: try manifest("arm64-kk-wine11.18-r3")), "nothing after the revision")
        XCTAssertNil(GamePageCopy.engineDifference(kk, besides: try manifest("arm64-wine11.18-r3")))
        XCTAssertEqual(GamePageCopy.engineDifference(try manifest("x64-crossover26.3-r36"), besides: try manifest("x64-crossover26.3-r33")), "D3DMetal 4.0 beta 3")
        XCTAssertEqual(GamePageCopy.engineDifference(try manifest("x64-crossover26.3-r36"), besides: try manifest("x64-crossover26.3-r24")), "D3DMetal 4.0 beta 3",
                       "r24 has D3DMetal 4.0 beta 2")
        XCTAssertNil(GamePageCopy.engineDifference(try manifest("x64-crossover26.3-r37"), besides: try manifest("x64-crossover26.3-r36")))
        // The Forza Horizon 6 route ask from the player's arm64 environment names the KosmicKrisp line.
        let route = try recipe(pin: "arm64-kk-wine11.18-r5", verifiedOn: "arm64-kk-wine11.18-r3")
        let r6 = try manifest("arm64-wine11.18-r6")
        XCTAssertEqual(GamePageCopy.engineAskTitle(recipe: route, manifest: kk, current: r6),
                       "Drunken Goddess Reflux needs the Wine 11.18 native arm64 (preview, KosmicKrisp) r5 engine")
        XCTAssertTrue(GamePageCopy.engineAsk(recipe: route, manifest: kk, installed: true, others: 0, memoryMB: 65536, current: r6)
            .hasPrefix("Drunken Goddess Reflux is set up for the Wine 11.18 native arm64 (preview, KosmicKrisp) r5 engine, and this environment is not on it."))
    }
}
