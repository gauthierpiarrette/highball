import Foundation

/// The graphics mode Play decides for a launch (AppState.launch), why, and what the launch hands its runner, worked
/// out in one place so that a launch from every store runs in it. Before 0.10.33 only the Steam path worked the
/// database row's mode out again (launchGame). Epic, GOG, Battle.net and added programs ran with the environment's
/// mode while the game page and the D3DMetal ask went by the row, which the licence ask hid until #929 moved it after
/// the fix: Cyberpunk 2077 from GOG or Epic would then launch on DXMT for good once the licence was accepted (found by
/// reading, the review of 0.10.33).
public struct PlayMode: Equatable, Sendable {
    /// What made `wanted` the mode. The D3DMetal ask says it (GamePageCopy.d3dMetalAsk): it used to say the
    /// environment was set to D3DMetal whenever the row was not, which was false for the Direct3D 12 take-over and for
    /// a game the player set to D3DMetal (highball#138, #139).
    public enum Reason: Equatable, Sendable {
        /// The caller asked for it, the D3DMetal ask's other mode.
        case requested
        /// The player's Mode for this game.
        case playerChoice
        /// The game's fix sets a mode for this game (Recipe.gameRenderer).
        case fix
        /// The database row's verified mode.
        case row
        /// An added program's own mode.
        case program
        /// The environment's mode.
        case environment
        /// The program needs Direct3D 12 and `replacing`, the mode chosen for it, has none (Renderer.direct3D12TakeOver).
        case direct3D12(replacing: Renderer)
    }

    /// The mode Play checks the engine and the licence for.
    public var wanted: Renderer
    public var reason: Reason
    /// The request the launch carries (BottleSettings.launchRenderer, or the take-over's mode). Nil when the row, an
    /// added program's own mode or the environment decided. The Steam path is given this and works the row out itself.
    public var request: Renderer?
    /// What a launch from any other store hands its runner (BottleSettings.runnerRenderer, `given(to:)`).
    public var handed: Renderer?

    public init(wanted: Renderer, reason: Reason, request: Renderer?, handed: Renderer?) {
        self.wanted = wanted; self.reason = reason; self.request = request; self.handed = handed
    }

    /// What the launch from `source` is given of the two (AppState.launch): `handed`, the mode Play decided, for Epic,
    /// GOG, Battle.net and added programs. Steam gets `request` and works the row out itself by app id (launchGame), as
    /// it always did. So does an added program its GOG tile stands for (`playsAsGOGGame`): launch(pin:) plays it as that
    /// GOG game, where a request comes before the game's own Mode for this game and fix, so a mode the program's tile
    /// only got from a row beat the player's choice for the game (Ghostrunner added with -dx12 played on the row's DXMT,
    /// not the D3DMetal its GOG page was set to, the review of 0.10.33).
    public static func given(to source: LibrarySource, playsAsGOGGame: Bool = false, request: Renderer?, handed: Renderer?) -> Renderer? {
        switch source {
        case .steam: return request
        case .pin where playsAsGOGGame: return request
        case .epic, .gog, .pin, .battlenet: return handed
        }
    }
}

/// Play's ask before a launch in D3DMetal on an engine where Apple's licence is not accepted yet (AppState.pendingD3DMetal,
/// shown by HighballApp's d3dMetalAsk). Its message and the other mode it offers come from the same `reason` and the
/// same program, so the text never names a way out the buttons do not have.
public struct D3DMetalAsk {
    public let item: LibraryItem
    public let engine: InstalledEngine
    public let reason: PlayMode.Reason
    /// The program only has DirectX 12 (ProgramNeeds.wantsDirect3D12), so DXMT is no way out for it.
    public let needsDirect3D12: Bool

    /// `programNeedsDirect3D12` reads the program's imports, so it is asked only when the take-over has not answered.
    public init(item: LibraryItem, engine: InstalledEngine, reason: PlayMode.Reason, programNeedsDirect3D12: () -> Bool) {
        self.item = item; self.engine = engine; self.reason = reason
        if case .direct3D12 = reason { needsDirect3D12 = true } else { needsDirect3D12 = programNeedsDirect3D12() }
    }

    public func message(entry: GameDBEntry?) -> String {
        GamePageCopy.d3dMetalAsk(title: item.title, entry: entry, reason: reason, needsDirect3D12: needsDirect3D12, engine: engine)
    }

    /// The mode of the ask's Play with button, nil for none.
    public func alternative(entry: GameDBEntry?) -> Renderer? {
        GamePageCopy.d3dMetalAskAlternative(entry: entry, reason: reason, engine: engine, needsDirect3D12: needsDirect3D12)
    }
}

extension BottleSettings {
    /// What Play decides for a launch of the game `entry` is the row of: `Renderer.choose`, then the Direct3D 12
    /// take-over. `requested` is the caller's mode, `gameOverride` the player's Mode for this game, `pin` an added
    /// program's own mode. The engine and the licence are the caller's to check against `wanted`.
    public func playMode(for entry: GameDBEntry?, requested: Renderer? = nil, gameOverride: Renderer? = nil, pin: Renderer? = nil,
                         engine: InstalledEngine, programNeedsDirect3D12: () -> Bool) -> PlayMode {
        let request = launchRenderer(for: entry, requested: requested, gameOverride: gameOverride, pin: pin)
        let row = entry?.effectiveRenderer()
        let nativeVulkan = entry?.nativeVulkan == true
        let chosen = Renderer.choose(requested: request, gameOverride: gameOverride, row: row, environmentExplicit: rendererExplicit,
                                     pin: pin, environment: renderer, nativeVulkan: nativeVulkan)
        if let instead = Renderer.direct3D12TakeOver(chosen: chosen, requested: request, gameOverride: gameOverride, row: row,
                                                     environmentExplicit: rendererExplicit, nativeVulkan: nativeVulkan, engine: engine,
                                                     programNeedsDirect3D12: programNeedsDirect3D12) {
            return PlayMode(wanted: instead, reason: .direct3D12(replacing: chosen), request: instead, handed: instead)
        }
        // In Renderer.choose's order. A native Vulkan title weighs no row and no per-game mode.
        let reason: PlayMode.Reason
        if requested != nil { reason = .requested }
        else if request == nil {
            reason = !nativeVulkan && !rendererExplicit && row != nil ? .row : pin != nil && !nativeVulkan ? .program : .environment
        } else { reason = gameOverride != nil ? .playerChoice : .fix }
        return PlayMode(wanted: chosen, reason: reason, request: request,
                        handed: runnerRenderer(request: request, row: reason == .row ? chosen : nil, program: pin))
    }

    /// The mode a launch hands its runner once Play has decided: the request, else the row's verified mode unless the
    /// environment's mode is the player's own or the program has a mode of its own (which Pin.launching keeps), else
    /// nil, the environment's own mode, which the runner degrades with a note when the engine lacks it. The Steam path
    /// (launchGame) calls it with the row it finds by app id, every other store through `playMode`.
    public func runnerRenderer(request: Renderer?, row: Renderer?, program: Renderer? = nil) -> Renderer? {
        request ?? (rendererExplicit || program != nil ? nil : row)
    }

    /// The mode an added program started from the environment's Programs list runs with, and why: its own, else the
    /// player's Mode for its game, else its game's fix, else the environment's. That start skips Play, so a row's mode
    /// does not apply. The D3DMetal ask names the reason (launch(pin:)).
    public func programMode(for entry: GameDBEntry?, own: Renderer?, gameOverride: Renderer?) -> (renderer: Renderer?, reason: PlayMode.Reason) {
        let mode = launchRenderer(for: entry, requested: own, gameOverride: gameOverride)
        guard mode != nil else { return (nil, .environment) }
        return (mode, own != nil ? .program : gameOverride != nil ? .playerChoice : .fix)
    }
}
