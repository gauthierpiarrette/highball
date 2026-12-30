import XCTest
@testable import HighballKit

/// The review of 0.10.33: Play decided a game's mode (the row's D3DMetal for Cyberpunk 2077) and only the Steam path
/// launched in it. Epic, GOG, Battle.net and added programs were handed the request alone, so after the licence was
/// accepted they ran on the environment's DXMT. The D3DMetal ask also said the environment was set to D3DMetal
/// whenever the row was not, and offered DXMT to a program that only has DirectX 12.
final class PlayModeTests: EnglishCopyTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "hb-playmode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func engine(ships: [String] = ["dxmt", "dxvk", "d9vk", "d3dmetal"], accepted: Bool) throws -> InstalledEngine {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "spike/engine-manifest.json")
        var m = try EngineManifest.load(from: url)
        m.acceptedLicenses = accepted ? [EngineManifest.gatedRenderers["d3dmetal"]!] : nil
        let engineRoot = root.appending(path: UUID().uuidString)
        for name in ships {
            try FileManager.default.createDirectory(at: engineRoot.appending(path: "frameworks/renderer/\(name)/wine"), withIntermediateDirectories: true)
        }
        return InstalledEngine(manifest: m, root: engineRoot)
    }

    private func settings(_ renderer: Renderer = .dxmt, explicit: Bool = false) -> BottleSettings {
        var s = BottleSettings(name: "Gaming", engineID: "e")
        s.renderer = renderer
        s.rendererExplicit = explicit
        return s
    }

    private func row(_ renderer: Renderer?, nativeVulkan: Bool = false) throws -> GameDBEntry {
        var e = try JSONDecoder().decode(GameDBEntry.self, from: Data(#"{"id":"cyberpunk-2077","title":"Cyberpunk 2077","steam_appid":1091500,"status":"verified-local"}"#.utf8))
        e.renderer = renderer
        e.nativeVulkan = nativeVulkan ? true : nil
        return e
    }

    // MARK: Every store launches in the mode Play decided

    /// Cyberpunk 2077 from GOG or Epic, Automatic on DXMT, its row and fix on D3DMetal, the licence accepted: the launch
    /// is handed D3DMetal. At 3849c98 GOG and Epic were handed nil and ran on DXMT.
    func testAGOGOrEpicLaunchRunsTheRowsModeOnceTheLicenceIsAccepted() throws {
        let cyberpunk = try row(.d3dmetal)
        let mode = settings().playMode(for: cyberpunk, engine: try engine(accepted: true), programNeedsDirect3D12: { false })
        XCTAssertEqual(mode.wanted, .d3dmetal)
        XCTAssertEqual(mode.reason, .row)
        XCTAssertEqual(mode.handed, .d3dmetal, "Epic, GOG and Battle.net launch in the row's mode")
        XCTAssertNil(mode.request, "the Steam path gets no request and works the row out itself, as before")
        // An added program with no mode of its own plays in it too.
        XCTAssertEqual(Pin(name: "Cyberpunk2077", path: "Games/Cyberpunk/bin/x64/Cyberpunk2077.exe").launching(with: mode.handed).renderer, .d3dmetal)
        // Before the licence, the same decision is what Play asks about.
        let asking = settings().playMode(for: cyberpunk, engine: try engine(accepted: false), programNeedsDirect3D12: { false })
        XCTAssertEqual(asking.wanted.availability(in: try engine(accepted: false)), .needsLicence("apple-gptk-license-2023-08-17"))
        XCTAssertEqual(asking.reason, .row)
    }

    func testAnExplicitEnvironmentModeIsTheEnvironmentsOwn() throws {
        let mode = settings(.dxvk, explicit: true).playMode(for: try row(.d3dmetal), engine: try engine(accepted: true), programNeedsDirect3D12: { false })
        XCTAssertEqual(mode.wanted, .dxvk)
        XCTAssertEqual(mode.reason, .environment)
        XCTAssertNil(mode.handed, "the runner keeps its own path to the environment's mode (#29)")
        XCTAssertNil(settings(.dxvk).playMode(for: nil, engine: try engine(accepted: true), programNeedsDirect3D12: { false }).handed,
                     "no row: the environment's mode, as before")
    }

    /// #929's per-game recipe mode still beats an explicit environment, the player's Mode for this game beats it, and a
    /// caller's mode beats both.
    func testAFixsGameModeAndThePlayersChoiceStillWin() throws {
        var s = settings(.dxvk, explicit: true)
        s.gameRenderers["cyberpunk-2077"] = .d3dmetal
        let full = try engine(ships: ["dxmt", "dxvk", "d9vk", "d3dmetal", "vkd3d"], accepted: true)
        let fix = s.playMode(for: try row(.dxmt), engine: full, programNeedsDirect3D12: { false })
        XCTAssertEqual(fix.wanted, .d3dmetal)
        XCTAssertEqual(fix.reason, .fix)
        XCTAssertEqual(fix.handed, .d3dmetal)
        XCTAssertEqual(fix.request, .d3dmetal, "a request, so the Steam path gets it too")
        let player = s.playMode(for: try row(.dxmt), gameOverride: .vkd3d, engine: full, programNeedsDirect3D12: { false })
        XCTAssertEqual(player.wanted, .vkd3d)
        XCTAssertEqual(player.reason, .playerChoice)
        XCTAssertEqual(player.handed, .vkd3d)
        let caller = s.playMode(for: try row(.dxmt), requested: .dxmt, gameOverride: .vkd3d, engine: full, programNeedsDirect3D12: { false })
        XCTAssertEqual(caller.wanted, .dxmt)
        XCTAssertEqual(caller.reason, .requested)
        XCTAssertEqual(caller.handed, .dxmt)
    }

    func testTheDirect3D12TakeOverStillApplies() throws {
        let full = try engine(accepted: false)
        let takeOver = settings(.dxmt, explicit: true).playMode(for: nil, engine: full, programNeedsDirect3D12: { true })
        XCTAssertEqual(takeOver.wanted, .d3dmetal)
        XCTAssertEqual(takeOver.reason, .direct3D12(replacing: .dxmt))
        XCTAssertEqual(takeOver.request, .d3dmetal)
        XCTAssertEqual(takeOver.handed, .d3dmetal)
        XCTAssertEqual(takeOver.wanted.availability(in: full), .needsLicence("apple-gptk-license-2023-08-17"), "so Play asks")
        // A row's verified mode stands in an Automatic environment, as before.
        let rowStands = settings().playMode(for: try row(.dxmt), engine: full, programNeedsDirect3D12: { true })
        XCTAssertEqual(rowStands.wanted, .dxmt)
        XCTAssertEqual(rowStands.reason, .row)
        // A program with its own DXVK gives way too (highball#138, #139).
        let program = settings().playMode(for: nil, pin: .dxvk, engine: full, programNeedsDirect3D12: { true })
        XCTAssertEqual(program.reason, .direct3D12(replacing: .dxvk))
        XCTAssertEqual(Pin(name: "One", path: "One.exe", renderer: .dxvk).launching(with: program.handed).renderer, .d3dmetal)
    }

    /// A program's own mode stays what its launch runs (Pin.launching(with: nil)), as before, and a native Vulkan title
    /// gets no row's mode from any store but Steam.
    func testAProgramsOwnModeAndANativeVulkanTitleKeepTheirLaunch() throws {
        let full = try engine(accepted: true)
        let own = settings().playMode(for: try row(.d3dmetal), pin: .dxvk, engine: full, programNeedsDirect3D12: { false })
        XCTAssertNil(own.handed)
        XCTAssertEqual(Pin(name: "One", path: "One.exe", renderer: .dxvk).launching(with: own.handed).renderer, .dxvk)
        let alone = settings().playMode(for: nil, pin: .dxvk, engine: full, programNeedsDirect3D12: { false })
        XCTAssertEqual(alone.reason, .program)
        XCTAssertNil(alone.handed)
        let vulkan = settings(.dxvk).playMode(for: try row(.dxmt, nativeVulkan: true), engine: full, programNeedsDirect3D12: { true })
        XCTAssertEqual(vulkan.wanted, .dxvk)
        XCTAssertEqual(vulkan.reason, .environment)
        XCTAssertNil(vulkan.handed)
    }

    /// What the Steam path launches with is what it was at 3849c98: launchGame's own rule, and the request launch()
    /// gives it, over every combination of the inputs.
    func testTheSteamPathIsUnchanged() throws {
        let modes: [Renderer?] = [nil] + Renderer.allCases.map(Optional.some)
        for explicit in [false, true] {
            let s = settings(.dxmt, explicit: explicit)
            for preferred in modes {
                for row in modes {
                    XCTAssertEqual(s.runnerRenderer(request: preferred, row: row), preferred ?? (explicit ? nil : row),
                                   "launchGame at 3849c98: preferred ?? (rendererExplicit ? nil : row)")
                }
            }
        }
        let engines = [try engine(accepted: true), try engine(accepted: false), try engine(ships: ["dxvk", "vkd3d"], accepted: false)]
        for engine in engines {
            for environment in [Renderer.dxmt, .dxvk] {
                for explicit in [false, true] {
                    for rowMode in [nil, Renderer.d3dmetal, .dxvk] {
                        for nativeVulkan in [false, true] {
                            for fixMode in [nil, Renderer.d3dmetal] {
                                for gameOverride in [nil, Renderer.vkd3d] {
                                    for requested in [nil, Renderer.dxmt] {
                                        for pin in [nil, Renderer.dxvk] {
                                            for d3d12 in [false, true] {
                                                var s = settings(environment, explicit: explicit)
                                                if let fixMode { s.gameRenderers["cyberpunk-2077"] = fixMode }
                                                let entry = try row(rowMode, nativeVulkan: nativeVulkan)
                                                // AppState.launch at 3849c98, up to the availability check.
                                                var renderer = s.launchRenderer(for: entry, requested: requested, gameOverride: gameOverride, pin: pin)
                                                var wanted = Renderer.choose(requested: renderer, gameOverride: gameOverride, row: entry.effectiveRenderer(),
                                                                             environmentExplicit: explicit, pin: pin, environment: environment, nativeVulkan: nativeVulkan)
                                                if let instead = Renderer.direct3D12TakeOver(chosen: wanted, requested: renderer, gameOverride: gameOverride,
                                                                                             row: entry.effectiveRenderer(), environmentExplicit: explicit,
                                                                                             nativeVulkan: nativeVulkan, engine: engine, programNeedsDirect3D12: { d3d12 }) {
                                                    wanted = instead
                                                    renderer = instead
                                                }
                                                let mode = s.playMode(for: entry, requested: requested, gameOverride: gameOverride, pin: pin,
                                                                      engine: engine, programNeedsDirect3D12: { d3d12 })
                                                let inputs = "\(environment) explicit=\(explicit) row=\(String(describing: rowMode)) vulkan=\(nativeVulkan) fix=\(String(describing: fixMode)) override=\(String(describing: gameOverride)) requested=\(String(describing: requested)) pin=\(String(describing: pin)) d3d12=\(d3d12)"
                                                XCTAssertEqual(mode.request, renderer, "what Steam is handed: \(inputs)")
                                                XCTAssertEqual(mode.wanted, wanted, "what Play checks the licence and the engine for: \(inputs)")
                                                if pin == nil {
                                                    XCTAssertEqual(mode.handed, mode.request ?? (explicit || nativeVulkan ? nil : rowMode),
                                                                   "every other store: the request, else the row's mode Play weighed: \(inputs)")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// A program started from the Programs list: its own mode, the player's for its game, its game's fix, the
    /// environment's, as launch(pin:) had it, and the reason its ask names.
    func testAProgramStartedFromTheProgramsListKeepsItsOrder() throws {
        var s = settings()
        let entry = try row(.d3dmetal)
        XCTAssertTrue(s.programMode(for: entry, own: nil, gameOverride: nil) == (nil, .environment), "a row's mode is Play's alone")
        s.gameRenderers["cyberpunk-2077"] = .d3dmetal
        XCTAssertTrue(s.programMode(for: entry, own: nil, gameOverride: nil) == (.d3dmetal, .fix))
        XCTAssertTrue(s.programMode(for: entry, own: nil, gameOverride: .dxvk) == (.dxvk, .playerChoice))
        XCTAssertTrue(s.programMode(for: entry, own: .d3dmetal, gameOverride: .dxvk) == (.d3dmetal, .program))
        for own in [nil, Renderer.dxvk] {
            for override in [nil, Renderer.vkd3d] {
                XCTAssertEqual(s.programMode(for: entry, own: own, gameOverride: override).renderer,
                               s.launchRenderer(for: entry, requested: own, gameOverride: override), "launch(pin:) at 3849c98")
            }
        }
    }

    // MARK: The D3DMetal ask says why

    func testTheAskSaysWhyD3DMetalWasChosen() throws {
        let takeOver = GamePageCopy.d3dMetalAsk(title: "Unreal Game", entry: nil, reason: .direct3D12(replacing: .dxmt))
        XCTAssertTrue(takeOver.contains("Unreal Game needs DirectX 12, which DXMT (DirectX 11 on Metal) does not have, so Play picks D3DMetal for it."), takeOver)
        XCTAssertFalse(takeOver.contains("is set to D3DMetal"), "the environment is on DXMT: \(takeOver)")
        let player = GamePageCopy.d3dMetalAsk(title: "Palia", entry: try row(.dxmt), reason: .playerChoice)
        XCTAssertTrue(player.contains("D3DMetal is the mode set for Palia under Mode for this game."), player)
        XCTAssertFalse(player.contains("environment"), player)
        let program = GamePageCopy.d3dMetalAsk(title: "Launcher", entry: nil, reason: .program)
        XCTAssertTrue(program.contains("Launcher is set to D3DMetal in its program settings."), program)
        XCTAssertTrue(GamePageCopy.d3dMetalAsk(title: "X", entry: nil, reason: .requested).contains("This launch of X asks for D3DMetal."))
        XCTAssertTrue(GamePageCopy.d3dMetalAsk(title: "X", entry: try row(.dxmt), reason: .fix).contains("The fix for X requests D3DMetal for this game only."))
        XCTAssertTrue(GamePageCopy.d3dMetalAsk(title: "X", entry: try row(.d3dmetal), reason: .row).contains("no other graphics mode"))
        let environment = GamePageCopy.d3dMetalAsk(title: "X", entry: nil, reason: .environment)
        XCTAssertTrue(environment.hasPrefix("The environment X runs in is set to D3DMetal"), environment)
        for ask in [takeOver, player, program] {
            XCTAssertFalse(ask.contains(";"), ask)
            XCTAssertTrue(ask.hasPrefix("Highball already includes it. Turning it on means accepting Apple's licence"), ask)
        }
    }

    /// The reason Play records is the one the ask names: a take-over in an environment set to DXMT by hand.
    func testATakeOverAskNamesTheTakeOverNotTheEnvironment() throws {
        let locked = try engine(accepted: false)
        let mode = settings(.dxmt, explicit: true).playMode(for: nil, engine: locked, programNeedsDirect3D12: { true })
        guard case .needsLicence = mode.wanted.availability(in: locked) else { return XCTFail("Play asks") }
        let ask = GamePageCopy.d3dMetalAsk(title: "Unreal Game", entry: nil, reason: mode.reason)
        XCTAssertTrue(ask.contains("needs DirectX 12"), ask)
        XCTAssertFalse(ask.contains("is set to D3DMetal"), ask)
    }

    /// A program that needs DirectX 12 is offered vkd3d-proton where the engine runs it, else no other mode: Play with
    /// DXMT stopped it at "Shader model 6.0 is required" (highball#139). A program with a DirectX 11 path is offered what
    /// it was.
    func testATakeOverAskOffersOnlyAModeWithDirectX12() throws {
        let withVkd3d = try engine(ships: ["dxmt", "dxvk", "d9vk", "d3dmetal", "vkd3d"], accepted: false)
        let withoutVkd3d = try engine(accepted: false)
        let takeOver = PlayMode.Reason.direct3D12(replacing: .dxmt)
        XCTAssertEqual(GamePageCopy.d3dMetalAskAlternative(entry: nil, reason: takeOver, engine: withVkd3d), .vkd3d)
        XCTAssertNil(GamePageCopy.d3dMetalAskAlternative(entry: nil, reason: takeOver, engine: withoutVkd3d), "only Not now")
        XCTAssertNil(GamePageCopy.d3dMetalAskAlternative(entry: try row(.dxmt), reason: takeOver, engine: withoutVkd3d), "never DXMT")
        // As before for a program with a DirectX 11 path: a mode the row recorded as working, else DXMT when no row needs
        // D3DMetal.
        var works = try row(.d3dmetal)
        works.rendererResults = ["dxvk": GameDBEntry.RendererResult(verdict: "works", detail: nil)]
        for reason in [PlayMode.Reason.environment, .playerChoice, .program, .fix, .requested, .row] {
            XCTAssertEqual(GamePageCopy.d3dMetalAskAlternative(entry: nil, reason: reason, engine: withVkd3d), .dxmt, "\(reason)")
            XCTAssertEqual(GamePageCopy.d3dMetalAskAlternative(entry: try row(.dxmt), reason: reason, engine: withVkd3d), .dxmt, "\(reason)")
            XCTAssertNil(GamePageCopy.d3dMetalAskAlternative(entry: try row(.d3dmetal), reason: reason, engine: withVkd3d), "\(reason)")
            XCTAssertEqual(GamePageCopy.d3dMetalAskAlternative(entry: works, reason: reason, engine: withVkd3d), .dxvk, "\(reason)")
        }
        // A program that only has DirectX 12 never gets DXMT, whatever made D3DMetal the mode: a per-game pick
        // (highball#138), a fix, the environment, its own setting. A mode the row recorded as working still stands.
        for reason in [PlayMode.Reason.environment, .playerChoice, .program, .fix, .requested, .row] {
            for entry in [nil, try row(.dxmt)] {
                XCTAssertEqual(GamePageCopy.d3dMetalAskAlternative(entry: entry, reason: reason, engine: withVkd3d, needsDirect3D12: true), .vkd3d, "\(reason)")
                XCTAssertNil(GamePageCopy.d3dMetalAskAlternative(entry: entry, reason: reason, engine: withoutVkd3d, needsDirect3D12: true), "\(reason)")
            }
            XCTAssertNil(GamePageCopy.d3dMetalAskAlternative(entry: try row(.d3dmetal), reason: reason, engine: withVkd3d, needsDirect3D12: true), "\(reason)")
            XCTAssertEqual(GamePageCopy.d3dMetalAskAlternative(entry: works, reason: reason, engine: withoutVkd3d, needsDirect3D12: true), .dxvk, "\(reason)")
        }
    }

    /// The second way into R2: an Unreal 5 game with no row whose exe only has DirectX 12, Automatic on DXMT, set to
    /// D3DMetal under Mode for this game before the licence. Play decides D3DMetal for the player's choice, so the
    /// take-over never looks, and the ask offered Play with DXMT, a request that launched it on DXMT (highball#139).
    func testAPerGameD3DMetalPickForADirectX12OnlyGameIsNotOfferedDXMT() throws {
        let cases: [(InstalledEngine, Renderer?)] = [(try engine(ships: ["dxmt", "dxvk", "d9vk", "d3dmetal", "vkd3d"], accepted: false), .vkd3d),
                                                     (try engine(accepted: false), nil)]
        for (locked, offered) in cases {
            let mode = settings().playMode(for: nil, gameOverride: .d3dmetal, engine: locked, programNeedsDirect3D12: { true })
            XCTAssertEqual(mode.reason, .playerChoice)
            guard case .needsLicence = mode.wanted.availability(in: locked) else { return XCTFail("Play asks") }
            let ask = D3DMetalAsk(item: game("Unreal Game"), engine: locked, reason: mode.reason, programNeedsDirect3D12: { true })
            XCTAssertEqual(ask.alternative(entry: nil), offered)
            XCTAssertFalse(ask.message(entry: nil).contains("DXMT"), ask.message(entry: nil))
            // The same environment set to D3DMetal by hand: the ask does not recommend DXMT either.
            let byHand = settings(.d3dmetal, explicit: true).playMode(for: nil, engine: locked, programNeedsDirect3D12: { true })
            XCTAssertEqual(byHand.reason, .environment)
            let environment = D3DMetalAsk(item: game("Unreal Game"), engine: locked, reason: byHand.reason, programNeedsDirect3D12: { true })
            XCTAssertEqual(environment.alternative(entry: nil), offered)
            XCTAssertEqual(environment.message(entry: nil), "Highball already includes it. Turning it on means accepting Apple's licence, which allows non-commercial use. The environment Unreal Game runs in is set to D3DMetal. Nothing to download and nothing sent to Apple.")
        }
    }

    /// An environment set to D3DMetal by hand, before the licence, for a game whose row is D3DMetal and records no other
    /// mode as working (Forza Horizon 6, 76 rows like it): the ask says the database has nothing else, as 3849c98 did,
    /// and offers no other mode. This build said DXMT works for most games with no DXMT button (the review of 0.10.33).
    func testAnEnvironmentSetToD3DMetalByHandKeepsTheRowsConsequence() throws {
        let locked = try engine(accepted: false)
        var forza = try row(.d3dmetal)
        forza.rendererResults = ["dxmt": GameDBEntry.RendererResult(verdict: "fails", detail: "DirectX 12 only, DXMT has no DirectX 12")]
        let mode = settings(.d3dmetal, explicit: true).playMode(for: forza, engine: locked, programNeedsDirect3D12: { true })
        XCTAssertEqual(mode.reason, .environment)
        let ask = D3DMetalAsk(item: game("Forza Horizon 6"), engine: locked, reason: mode.reason, programNeedsDirect3D12: { true })
        XCTAssertNil(ask.alternative(entry: forza))
        XCTAssertTrue(ask.message(entry: forza).contains("The database records no other graphics mode as working for Forza Horizon 6"), ask.message(entry: forza))
        XCTAssertFalse(ask.message(entry: forza).contains("DXMT"), ask.message(entry: forza))
        // With another mode recorded as working, the text and the button name the same one.
        forza.rendererResults = ["dxvk": GameDBEntry.RendererResult(verdict: "works", detail: nil)]
        XCTAssertEqual(ask.alternative(entry: forza), .dxvk)
        XCTAssertTrue(ask.message(entry: forza).contains("still runs on DXVK"), ask.message(entry: forza))
    }

    /// Over every reason, row and program, the ask's text names no way out its buttons lack: DXMT only with a DXMT
    /// button, a recorded mode only with that mode's button, "nothing else to try" only with no button.
    func testTheAskNamesOnlyTheWayOutItOffers() throws {
        var works = try row(.d3dmetal)
        works.rendererResults = ["dxvk": GameDBEntry.RendererResult(verdict: "works", detail: nil)]
        var dxvkRow = try row(.dxvk)
        dxvkRow.rendererResults = ["dxvk": GameDBEntry.RendererResult(verdict: "works", detail: nil)]
        let entries: [GameDBEntry?] = [nil, try row(.dxmt), try row(.d3dmetal), works, dxvkRow]
        let reasons: [PlayMode.Reason] = [.environment, .playerChoice, .program, .fix, .requested, .row, .direct3D12(replacing: .dxmt)]
        let engines = [try engine(ships: ["dxmt", "dxvk", "d9vk", "d3dmetal", "vkd3d"], accepted: false), try engine(accepted: false)]
        for locked in engines {
            for reason in reasons {
                for needs in [false, true] {
                    let ask = D3DMetalAsk(item: game("X"), engine: locked, reason: reason, programNeedsDirect3D12: { needs })
                    // Play gives the reason .row only for a row whose own mode is D3DMetal.
                    for entry in entries where reason != .row || entry?.renderer == .d3dmetal {
                        let text = ask.message(entry: entry), other = ask.alternative(entry: entry)
                        let inputs = "\(reason) needs=\(needs) row=\(String(describing: entry?.renderer)) -> \(String(describing: other)): \(text)"
                        if text.contains("Playing with DXMT") { XCTAssertEqual(other, .dxmt, inputs) }
                        if text.contains("nothing else to try") { XCTAssertNil(other, inputs) }
                        if text.contains("still runs on DXVK") { XCTAssertEqual(other, .dxvk, inputs) }
                        if needs, other == .dxmt { XCTFail("DXMT offered to a DirectX 12 only program: \(inputs)") }
                        XCTAssertFalse(text.contains("is set to D3DMetal") && reason != .environment && reason != .program, inputs)
                    }
                }
            }
        }
    }

    /// The ask reads the program's imports only when the take-over has not already said it needs DirectX 12.
    func testTheAskReadsTheImportsOnlyWhenItMustKnow() throws {
        let locked = try engine(accepted: false)
        let takeOver = D3DMetalAsk(item: game("X"), engine: locked, reason: .direct3D12(replacing: .dxmt),
                                   programNeedsDirect3D12: { XCTFail("asked"); return false })
        XCTAssertTrue(takeOver.needsDirect3D12)
        var asked = 0
        let player = D3DMetalAsk(item: game("X"), engine: locked, reason: .playerChoice, programNeedsDirect3D12: { asked += 1; return false })
        XCTAssertFalse(player.needsDirect3D12)
        XCTAssertEqual(asked, 1)
    }

    // MARK: What each launch is given

    /// Steam keeps the request it always got, every other store gets the mode Play decided, and so does an added
    /// program unless its GOG tile stands for it.
    func testEachStoreIsGivenWhatPlayDecided() {
        for request in [nil, Renderer.vkd3d] {
            for handed in [nil, Renderer.d3dmetal] {
                XCTAssertEqual(PlayMode.given(to: .steam, request: request, handed: handed), request)
                XCTAssertEqual(PlayMode.given(to: .steam, playsAsGOGGame: true, request: request, handed: handed), request)
                for source in [LibrarySource.epic, .gog, .battlenet, .pin] {
                    XCTAssertEqual(PlayMode.given(to: source, request: request, handed: handed), handed, "\(source)")
                }
                XCTAssertEqual(PlayMode.given(to: .pin, playsAsGOGGame: true, request: request, handed: handed), request)
            }
        }
    }

    /// Ghostrunner from GOG in an Automatic DXMT environment, added again as Ghostrunner.exe -dx12, which keeps its own
    /// tile, and set to D3DMetal under Mode for this game on the GOG page. Play on the program's tile matches the
    /// Ghostrunner row (DXMT) by title. launch(pin:) plays it as the GOG game, where a request beats the GOG page's
    /// choice, so the program is given no row's mode and the GOG page's D3DMetal plays, as at 3849c98.
    func testAProgramItsGOGTileStandsForKeepsTheGOGGamesChoice() throws {
        let s = settings()
        var ghostrunner = try row(.dxmt)
        ghostrunner.id = "ghostrunner"
        let mode = s.playMode(for: ghostrunner, engine: try engine(accepted: true), programNeedsDirect3D12: { false })
        XCTAssertEqual(mode.reason, .row)
        XCTAssertEqual(mode.handed, .dxmt)
        let given = PlayMode.given(to: .pin, playsAsGOGGame: true, request: mode.request, handed: mode.handed)
        XCTAssertNil(given)
        let pin = Pin(name: "Ghostrunner", path: "GOG Games/Ghostrunner/Ghostrunner.exe").launching(with: given)
        // AppState.launch(pin:)'s GOG branch.
        XCTAssertEqual(s.launchRenderer(for: ghostrunner, requested: pin.renderer, gameOverride: .d3dmetal), .d3dmetal)
        // A program no GOG tile stands for plays in the row's mode (R1).
        XCTAssertEqual(PlayMode.given(to: .pin, request: mode.request, handed: mode.handed), .dxmt)
    }

    /// Each new sentence is a key of both dictionaries. Comparing a whole ask with the English one could not tell: the
    /// Chinese frame around it is translated already, so a missing sentence still changed the text.
    func testTheNewAskSentencesAreTranslated() throws {
        let keys = ["%@ needs DirectX 12, which %@ does not have, so Play picks D3DMetal for it.",
                    "D3DMetal is the mode set for %@ under Mode for this game.",
                    "This launch of %@ asks for D3DMetal.",
                    "%@ is set to D3DMetal in its program settings.",
                    "The environment %@ runs in is set to D3DMetal."]
        let reasons: [PlayMode.Reason] = [.direct3D12(replacing: .dxmt), .playerChoice, .requested, .program]
        for (key, reason) in zip(keys, reasons) {
            XCTAssertTrue(GamePageCopy.d3dMetalAsk(title: "X", entry: nil, reason: reason).contains(String(format: key, "X", "DXMT (DirectX 11 on Metal)")), key)
        }
        XCTAssertTrue(GamePageCopy.d3dMetalAsk(title: "X", entry: nil, reason: .environment, needsDirect3D12: true).contains(String(format: keys[4], "X")))
        for key in keys {
            XCTAssertNotNil(L10n.fr[key], "fr: \(key)")
            XCTAssertNotNil(L10n.zhHans[key], "zh-Hans: \(key)")
        }
    }
}

private func game(_ title: String) -> HighballKit.LibraryItem {
    HighballKit.LibraryItem(source: .gog, id: "gog:\(title)", title: title, bottleName: "Gaming", installed: true)
}
