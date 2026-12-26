import Foundation
import CoreGraphics

/// Graphics backend applied to a bottle (or overridden per program).
public enum Renderer: String, Codable, CaseIterable, Sendable {
    /// Wine's own D3D-on-OpenGL. Slow; last resort.
    case wined3d
    /// D3D10/11 → Metal. Highball's default.
    case dxmt
    /// Apple's D3D11/12 → Metal. Only D3D12 path. Apple-licensed, optional download.
    case d3dmetal
    /// D3D9/10/11 → Vulkan → MoltenVK. Use for D3D9 titles.
    case dxvk
    /// D3D12 → Vulkan → MoltenVK through vkd3d-proton, with DXVK's DXGI and D3D11 beside it.
    /// The one route to DirectX 12 that does not go through Apple's D3DMetal, which lacks
    /// timestamp queries (#63) and stops at Shader Model 6.6 (highball-db #6). Built by us with
    /// two patches each; the overlay is the "vkd3d" renderer directory of an engine.
    case vkd3d

    /// Environment contributed by this renderer, given the engine that hosts it.
    public func environment(engine: InstalledEngine) throws -> [String: String] {
        var env: [String: String] = [:]
        switch self {
        case .wined3d:
            return env
        case .vkd3d:
            guard let dir = engine.rendererDir("vkd3d") else { throw HighballError.missing(unavailableReason(in: engine) ?? "vkd3d renderer in engine \(engine.id)") }
            env["WINEDLLPATH_PREPEND"] = Self.withD9VK(dir.appending(path: "wine").path, engine: engine)
            // DXVK's DXGI must serve vkd3d-proton (Wine's asks for a swapchain factory it does not
            // implement), so DXGI, D3D11 and D3D12 all come from the overlay, native first.
            env["WINEDLLOVERRIDES+"] = "dxgi,d3d11,d3d10core,d3d12,d3d12core=n,b"
            // MoltenVK lacks a few capabilities both libraries refuse to start without (transform
            // feedback, robustness2, null descriptors, depth clip, cull distance): these switches
            // turn those gates into warnings. Feature level and shader model are declared rather
            // than derived, at what D3DMetal declares, since Metal reports neither honestly.
            env["VKD3D_RELAX_DEVICE_CAPS"] = "1"
            env["DXVK_RELAX_FEATURES"] = "1"
            env["VKD3D_FEATURE_LEVEL"] = "12_0"
            env["VKD3D_SHADER_MODEL"] = "6_6"
            // The pipeline cache goes in the prefix, one folder per engine build (B2): without a
            // path vkd3d-proton writes it beside the game's executable, where it outlives the
            // MoltenVK and renderer builds that compiled it.
            env["VKD3D_SHADER_CACHE_PATH"] = Bottle.vkd3dCacheWindowsRoot + "\\" + engine.manifest.vkd3dCacheKey
        case .dxmt:
            guard let dir = engine.rendererDir("dxmt") else { throw HighballError.missing(unavailableReason(in: engine) ?? "dxmt renderer in engine \(engine.id)") }
            env["WINEDLLPATH_PREPEND"] = Self.withD9VK(dir.appending(path: "wine").path, engine: engine)
        case .d3dmetal:
            // The old text said "(optional component not installed?)" whether the files were absent or
            // merely unlicensed; #61's engine had them, and the reporter went looking for a download.
            guard let dir = engine.rendererDir("d3dmetal") else { throw HighballError.missing(unavailableReason(in: engine) ?? "d3dmetal renderer in engine \(engine.id)") }
            let external = dir.appending(path: "external").path
            // D3DMetal 3.0 has no timestamp queries (Guardians of the Galaxy, #63). When the engine
            // carries the timestamp shim, its d3d12.dll goes in front of D3DMetal's and serves them.
            // HB_D3D12_TSSHIM=0 in a program's environment leaves the shim loaded but idle.
            var overlays = dir.appending(path: "wine").path
            if let shim = engine.timestampShimDir(d3dmetal: dir) {
                overlays = shim.appending(path: "wine").path + ":" + overlays
                // The shim loads D3DMetal's d3d12.dll by this path: under its own name the real one
                // would come back as the shim (see InstalledEngine.timestampShimDir for the layout).
                env["HB_D3D12_REAL"] = "Z:" + shim.appending(path: "wine/\(engine.manifest.pe64LibDir)/\(InstalledEngine.shimRealName).dll").path.replacingOccurrences(of: "/", with: "\\")
            }
            // d3dmetal is 64-bit only, so 32-bit d3d10/11 falls through to dxmt instead of wined3d
            if let dxmt = engine.rendererDir("dxmt") { overlays += ":" + dxmt.appending(path: "wine").path }
            env["WINEDLLPATH_PREPEND"] = Self.withD9VK(overlays, engine: engine)
            env["CX_D3DMETALPATH"] = external
            env["DYLD_FALLBACK_LIBRARY_PATH+"] = external
            env["DYLD_FALLBACK_FRAMEWORK_PATH+"] = external
        case .dxvk:
            // DXVK's D3D10/11 live in the "dxvk" overlay, but its D3D9 ships in a *separate*
            // "d9vk" overlay. Both dirs must be on WINEDLLPATH_PREPEND or a D3D9 title's d3d9
            // resolves to builtin wined3d, whose D3D9 lacks the DF16/DF24 shadow-depth formats
            // Source's CSM check probes — CS:GO then quits with "graphics hardware does not
            // support all features (CSM)" (#21). d9vk is required for .dxvk: a missing overlay
            // must fail loudly, never silently regress D3D9 back to wined3d.
            guard let dxvk = engine.rendererDir("dxvk") else { throw HighballError.missing("dxvk renderer in engine \(engine.id)") }
            if let d9vk = engine.rendererDir("d9vk") {
                env["WINEDLLPATH_PREPEND"] = [d9vk.appending(path: "wine").path, dxvk.appending(path: "wine").path].joined(separator: ":")
                env["WINEDLLOVERRIDES+"] = "dxgi,d3d9,d3d10core,d3d11=n,b"
            } else if engine.manifest.direct3D9 == "wined3d" {
                // An engine that keeps Direct3D 9 on Wine's own and ships no d9vk at all (the
                // arm64 line, whose DXVK is built without its d3d9): DXVK serves 10 and 11 only.
                env["WINEDLLPATH_PREPEND"] = dxvk.appending(path: "wine").path
                env["WINEDLLOVERRIDES+"] = "dxgi,d3d10core,d3d11=n,b"
            } else {
                throw HighballError.missing("d9vk (DXVK D3D9) renderer in engine \(engine.id)")
            }
        }
        return env
    }

    /// Appends the d9vk overlay (DXVK's D3D9) to a Metal backend's DLL search path.
    ///
    /// The renderer setting chooses the D3D10/11/12 backend; D3D9 must not be collateral damage.
    /// Neither the dxmt nor the d3dmetal overlay ships a d3d9 for either architecture (d3dmetal's
    /// i386 directory is a symlink to cnc-ddraw's and holds only ddraw.dll), so without this a
    /// D3D9 title silently gets Wine's own wined3d, whose D3D9 lacks the DF16/DF24 shadow-depth
    /// formats Source's CSM check probes. Legacy CS:GO then refuses to start with "graphics
    /// hardware does not support all features (CSM)".
    ///
    /// 0.7.9 fixed this for the dxvk renderer only, leaving it live on dxmt — the DEFAULT — and
    /// on d3dmetal. Reproduced on a dxmt bottle 2026-08-30 with that exact dialog (issue #21).
    /// Appended, not prepended, so the chosen backend keeps priority for everything it does ship;
    /// d9vk contributes only d3d9.dll, so the two never collide.
    ///
    /// Degrades to the backend alone if the engine has no d9vk, rather than throwing: this is the
    /// default renderer's path, and an engine missing d9vk should still run D3D11 titles. The
    /// dxvk case keeps its hard failure, because there D3D9 is the whole point.
    private static func withD9VK(_ path: String, engine: InstalledEngine) -> String {
        // An engine can say Direct3D 9 is faster on Wine's own (the Wine 11 tree, highball#198);
        // then the automatic modes leave d9vk off and the explicit DXVK mode below keeps it.
        if engine.direct3D9UsesWined3d { return path }
        guard let d9vk = engine.rendererDir("d9vk") else { return path }
        return [path, d9vk.appending(path: "wine").path].joined(separator: ":")
    }

    /// Whether this mode has a Direct3D 12 a game can use. Wine's own d3d12 (vkd3d over
    /// MoltenVK) creates no device on a Mac, so only the two overlays count.
    public var servesDirect3D12: Bool { self == .d3dmetal || self == .vkd3d }

    /// The mode for a program that only has Direct3D 12 (`ProgramNeeds.direct3D12Only`) when
    /// `chosen` cannot serve it: D3DMetal when the engine ships it, licence accepted or still to
    /// ask for (the caller's licence flow handles that), else vkd3d, else `chosen` unchanged so
    /// the launch fails the way it did rather than in a new way. A program with a Direct3D 11
    /// path never comes here; the environment's choice stands for it.
    public static func forDirect3D12Only(chosen: Renderer, engine: InstalledEngine) -> Renderer {
        if chosen.servesDirect3D12 { return chosen }
        if Renderer.d3dmetal.availability(in: engine) != .notShipped { return .d3dmetal }
        if Renderer.vkd3d.availability(in: engine) == .available { return .vkd3d }
        return chosen
    }

    /// The mode a launch switches to because the program only has Direct3D 12 and the mode
    /// chosen for it has none, or nil when the chosen mode stands.
    ///
    /// A choice made for this game alone (the caller's mode, a per-game mode) always stands, and
    /// so does a native Vulkan title, which ignores the graphics mode. A database row's verified
    /// mode stands when it is what chose. An environment's explicit mode stands for every game it
    /// can run, but not for one it cannot run at all: Forza Horizon 6 imports Direct3D 12 and no
    /// other graphics API, its row says D3DMetal, and on an environment set to DXMT by hand the
    /// row was held back and nothing else stepped in, so the launch went to DXMT and stalled (the
    /// 0.10.9 release pass on an M4, 2026-10-06). The same environment without a row for the game
    /// already switched (highball#139), so a row could only make things worse, which it must not.
    /// The row's own mode is used when it has Direct3D 12, else `forDirect3D12Only` decides. The
    /// environment's setting does not change; this launch alone runs with the returned mode.
    /// `programNeedsDirect3D12` reads the program's imports, so it is asked last.
    public static func direct3D12TakeOver(chosen: Renderer, requested: Renderer?, gameOverride: Renderer?, row: Renderer?,
                                          environmentExplicit: Bool, nativeVulkan: Bool, engine: InstalledEngine,
                                          programNeedsDirect3D12: () -> Bool) -> Renderer? {
        guard !chosen.servesDirect3D12, requested == nil, gameOverride == nil, !nativeVulkan else { return nil }
        if row != nil, !environmentExplicit { return nil }
        guard programNeedsDirect3D12() else { return nil }
        if let row, row.servesDirect3D12, row.availability(in: engine) != .notShipped { return row }
        let instead = forDirect3D12Only(chosen: chosen, engine: engine)
        return instead == chosen ? nil : instead
    }

    /// The backend to offer after `current` failed on launch, cycling through the Metal-backed
    /// options. Direct3D 9 no longer constrains this: `withD9VK` attaches DXVK's d3d9 to every
    /// renderer, so switching backend can't drop D3D9 support the way it could before 0.7.17.
    public static func suggestion(after current: Renderer, d3dmetalAvailable: Bool = true, vkd3dAvailable: Bool = false) -> Renderer {
        let next: Renderer
        switch current {
        case .dxmt: next = .d3dmetal
        // After Apple's DirectX 12 fails, the other DirectX 12 route comes before giving up on
        // 12 altogether (#63: a title that D3DMetal crashes may run through vkd3d-proton).
        case .d3dmetal: next = vkd3dAvailable ? .vkd3d : .dxvk
        case .vkd3d: next = .dxvk
        case .dxvk, .wined3d: next = .dxmt
        }
        // Never suggest D3DMetal on an engine that does not ship it (or has not accepted the
        // licence): setting it would make every launch in the environment fail (review #2).
        if next == .d3dmetal && !d3dmetalAvailable { return current == .dxmt ? (vkd3dAvailable ? .vkd3d : .dxvk) : .dxmt }
        return next
    }

    // MARK: Availability (issue #61)

    /// Whether an engine can run this renderer, and if not, why: the files may be absent, or
    /// present but behind a licence that has not been accepted for that engine. The two need
    /// different actions, and the old single message ("optional component not installed?")
    /// sent a user whose engine had the files to reinstalling.
    public enum Availability: Equatable, Sendable {
        case available
        case needsLicence(String)
        case notShipped
        /// The engine has it, but this Mac's macOS is older than the mode needs.
        case needsMacOS(Int)
    }

    /// The macOS major version a mode needs, where it needs more than Highball itself (macOS 14).
    /// Every DXMT build Highball has shipped, from the Wine 10 r19 engine to Wine 11 r37, carries a
    /// built-in shader library compiled for macOS 15 (Metal language 3.2) next to its macOS 14 one,
    /// and on macOS 14 Metal refuses those shaders ("language version 3.2 which is incompatible with
    /// this OS", cs_clear_buffer_uint), so games drew nothing but the cursor (highball#584, Palia on
    /// an M2 Pro). Below it DXMT counts as unavailable, so a new environment starts on DXVK, a
    /// setting falls back with a note, and Play says why.
    public static let minimumMacOS: [Renderer: Int] = [.dxmt: 15]

    /// This Mac's macOS major version.
    public static var hostMacOSMajor: Int { ProcessInfo.processInfo.operatingSystemVersion.majorVersion }

    public func availability(in engine: InstalledEngine, macOSMajor: Int = Renderer.hostMacOSMajor) -> Availability {
        if self == .wined3d { return .available }
        if engine.rendererDir(rawValue) != nil {
            if let floor = Self.minimumMacOS[self], macOSMajor < floor { return .needsMacOS(floor) }
            return .available
        }
        if let gate = EngineManifest.gatedRenderers[rawValue], engine.ships(rawValue) { return .needsLicence(gate) }
        return .notShipped
    }

    /// One sentence for a person: what stops this renderer in `engine` and what to do. Nil when it runs.
    public func unavailableReason(in engine: InstalledEngine, macOSMajor: Int = Renderer.hostMacOSMajor) -> String? {
        let name = Self.displayName(self)
        switch availability(in: engine, macOSMajor: macOSMajor) {
        case .available: return nil
        case let .needsMacOS(floor):
            return "\(name) needs macOS \(floor) or later, and this Mac runs macOS \(macOSMajor). Update macOS, or choose another graphics mode."
        case .needsLicence:
            return "\(name) is in engine \(engine.id), but Apple's licence has not been accepted for that engine. Accept it in the environment's settings (Graphics → Review licence…), or choose another graphics mode."
        case .notShipped:
            return "engine \(engine.id) has no \(name). Switch the environment to an engine that has it (its settings → Advanced → Engine), or choose another graphics mode."
        }
    }

    /// A saved preference on a path without Play's licence prompt can fall back to the
    /// environment. Explicit launch requests still go through effectiveRenderer unchanged.
    public func ifAvailable(in engine: InstalledEngine, for program: String, note: (String) -> Void) -> Renderer? {
        guard let why = unavailableReason(in: engine) else { return self }
        note("\(program) asks for \(Self.displayName(self)), but \(why) Using the environment's mode.")
        return nil
    }

    /// The order a bottle-level setting degrades in when its renderer cannot run: Highball's
    /// default first, then Vulkan, then Wine's own D3D, which every engine has.
    public static let fallbackOrder: [Renderer] = [.dxmt, .dxvk, .wined3d]

    /// The best renderer `engine` can run in place of `wanted`. Never `wanted` itself.
    public static func fallback(for wanted: Renderer, in engine: InstalledEngine, macOSMajor: Int = Renderer.hostMacOSMajor) -> Renderer {
        fallbackOrder.first { $0 != wanted && $0.availability(in: engine, macOSMajor: macOSMajor) == .available } ?? .wined3d
    }

    /// The mode a new environment starts on: the first in `fallbackOrder` this engine can run.
    /// DXMT on every Intel engine, as before; DXVK on an engine without DXMT (the arm64 line),
    /// rather than a DXMT setting that would degrade at every launch.
    public static func defaultMode(for engine: InstalledEngine, macOSMajor: Int = Renderer.hostMacOSMajor) -> Renderer {
        fallbackOrder.first { $0.availability(in: engine, macOSMajor: macOSMajor) == .available } ?? .wined3d
    }

    public static func displayName(_ r: Renderer) -> String {
        switch r {
        case .wined3d: return "WineD3D"
        case .dxmt: return "DXMT"
        case .d3dmetal: return "D3DMetal"
        case .dxvk: return "DXVK"
        case .vkd3d: return "vkd3d-proton"
        }
    }
}

public enum WindowsVersion: String, Codable, CaseIterable, Sendable {
    case win7, win8, win81, win10, win11
}

public enum SyncMode: String, Codable, CaseIterable, Sendable {
    case none, esync, msync

    /// The mode a Wine environment selects: msync wins, then esync, else none.
    public init(environment env: [String: String]) {
        if env["WINEMSYNC"] == "1" { self = .msync }
        else if env["WINEESYNC"] == "1" { self = .esync }
        else { self = .none }
    }

    /// The two variables that select this mode. Both are always set: Wine treats an unset
    /// WINEMSYNC as on for msync-capable builds, so "off" has to be explicit.
    public var environment: [String: String] {
        switch self {
        case .none: return ["WINEMSYNC": "0", "WINEESYNC": "0"]
        case .esync: return ["WINEMSYNC": "0", "WINEESYNC": "1"]
        case .msync: return ["WINEMSYNC": "1", "WINEESYNC": "0"]
        }
    }
}

/// A pinned program inside a bottle.
public struct Pin: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID = UUID()
    public var name: String
    /// Path relative to the bottle's `drive_c`, or an absolute unix path (leading `/`)
    /// for programs that live outside the bottle — preinstalled games on the Mac side,
    /// which Wine reaches through its Z: drive.
    public var path: String
    public var arguments: [String] = []
    public var environment: [String: String] = [:]
    public var renderer: Renderer? = nil

    public init(name: String, path: String, arguments: [String] = [], environment: [String: String] = [:], renderer: Renderer? = nil) {
        self.name = name; self.path = path; self.arguments = arguments; self.environment = environment; self.renderer = renderer
    }

    /// Whether the program lives on the Mac outside its environment (an absolute path, which Wine
    /// reaches through its Z: drive). Only such a program can move to another environment, since one
    /// inside has its files in this environment's drive (highball#753).
    public var isOutsideEnvironment: Bool { path.hasPrefix("/") }

    /// This pin as one Play of it runs: the mode Play chose for the program (its page's Mode for
    /// this game, a Direct3D 12 take-over, a mode the engine lacks swapped for one it has) replaces
    /// the pin's own for that launch only. Play dropped it for programs, so a program set to Wine's
    /// own Direct3D on its page still ran with the environment's mode (highball-db#493).
    public func launching(with renderer: Renderer?) -> Pin {
        guard let renderer else { return self }
        var pin = self
        pin.renderer = renderer
        return pin
    }

    /// What a launch of this program carries: the variables the database game it is matched to got
    /// from its fix, then the program's own, which win. A program added by hand ran with its own
    /// variables only, so its game's page listed the fix's variables as applied while the launch
    /// dropped them, and Forza Horizon 6 started that way crashed on D3DMetal's default graphics card
    /// (highball#486).
    public func environment(withGame gameVariables: [String: String]) -> [String: String] {
        gameVariables.merging(environment) { $1 }
    }

    /// Where the pin's executable actually lives for a given bottle.
    public func executableURL(driveC: URL) -> URL {
        let named = launchURL(driveC: driveC)
        // Behind a link a Windows installer made (the EA app's EA Desktop\EA Desktop) the file is
        // only reachable through Wine's stub; on the Mac it sits at the link's target.
        if FileManager.default.fileExists(atPath: named.path) { return named }
        return WineReparsePoint.follow(named, driveC: driveC) ?? named
    }

    /// The path the pin names, links and all: what Wine is given, so the program finds itself where
    /// a Windows shortcut would start it. A path under Program Files (x86)\Steam, the Steam recipe's
    /// own pin, follows Steam to Program Files\Steam when its installer put it there (highball#695).
    public func launchURL(driveC: URL) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : SteamLibrary.resolve(path, driveC: driveC)
    }

    /// How to store a picked file's location in a pin: drive_c-relative when the file is
    /// inside the bottle, absolute otherwise. (Storing just a filename was the 0.7.x bug
    /// that made "Run and add to Programs" produce dead entries for outside-the-bottle exes.)
    public static func storagePath(for url: URL, driveC: URL) -> String {
        let prefix = driveC.path.hasSuffix("/") ? driveC.path : driveC.path + "/"
        // Case-insensitive: macOS APFS is case-insensitive by default, so a dropped URL's
        // casing can differ from the canonical bottles path. A case-sensitive match there
        // would wrongly store an absolute path for an in-bottle file.
        if url.path.lowercased().hasPrefix(prefix.lowercased()) {
            return String(url.path.dropFirst(prefix.count))
        }
        return url.path
    }

    enum CodingKeys: String, CodingKey { case id, name, path, arguments, environment, renderer }

    /// Lenient decode: hand-written recipe pins may omit id/arguments/environment.
    /// (The synthesized decoder treats defaulted non-optionals as required keys.)
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        arguments = try c.decodeIfPresent([String].self, forKey: .arguments) ?? []
        environment = try c.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        renderer = try c.decodeIfPresent(Renderer.self, forKey: .renderer)
    }
}

/// One-line editing of a pin's argument list. Double quotes group words; backslash
/// escapes only a following quote (so Windows paths like C:\Games pass through
/// untouched); everything else is literal.
public enum ArgumentLine {
    public static func split(_ line: String) -> [String] {
        var args: [String] = []
        var cur = ""
        var inQuotes = false
        var started = false
        var i = line.startIndex
        while i < line.endIndex {
            let ch = line[i]
            let next = line.index(after: i)
            if ch == "\\", next < line.endIndex, line[next] == "\"" {
                cur.append("\""); started = true
                i = line.index(after: next)
                continue
            }
            if ch == "\"" {
                inQuotes.toggle(); started = true
            } else if (ch == " " || ch == "\t") && !inQuotes {
                if started { args.append(cur); cur = ""; started = false }
            } else {
                cur.append(ch); started = true
            }
            i = next
        }
        if started { args.append(cur) }
        return args
    }

    public static func join(_ args: [String]) -> String {
        args.map { a in
            if a.isEmpty { return "\"\"" }
            let escaped = a.replacingOccurrences(of: "\"", with: "\\\"")
            let needsQuotes = a.contains(" ") || a.contains("\t")
            return needsQuotes ? "\"\(escaped)\"" : escaped
        }.joined(separator: " ")
    }
}

/// Persisted as `<bottle>/bottle.json` (older bottles: `gin.json`, still read as a fallback).
public struct BottleSettings: Codable, Sendable {
    /// 2: dxvkAsync no longer defaults on. Bottles written at 1 are migrated off once on load.
    public var formatVersion: Int = 3
    /// Set by the decoder when it migrated the settings; BottleStore.list() persists such bottles
    /// so the migration runs once. Not encoded.
    public internal(set) var needsSave = false
    public var name: String
    public var engineID: String
    public var renderer: Renderer = .dxmt
    /// True once the user explicitly chose a renderer (settings picker, CLI set/create flag).
    /// Recipes then keep their hands off it: a launcher recipe silently replacing an explicit
    /// choice cost a debugging session (issue #29, the AC-on-DXMT black screen).
    public var rendererExplicit: Bool = false
    /// The mode a recipe's renderer steps asked for while `rendererExplicit` held them back (RecipeRunner.apply), nil
    /// when none did. Going back to Automatic gives the environment that mode (`useAutomaticRenderer`), as the steps
    /// would have. Without it a fix applied over a mode set by hand never got its mode: the recipe counted as applied,
    /// so Play did not run the step again, and Drunken Goddess Reflux kept its black intro after the player chose
    /// Automatic (review of the 2026-12-25 renderer step fix).
    public var heldBackRenderer: Renderer?
    public var windowsVersion: WindowsVersion = .win10
    public var sync: SyncMode = .msync
    public var metalHUD: Bool = false
    public var advertiseAVX: Bool = false
    /// DXVK async pipeline compilation. Off, and deliberately so.
    ///
    /// The name oversells it: on a pipeline miss it does not compile in the background and draw
    /// later, it SKIPS THE DRAW and presents the frame without that geometry. Upstream DXVK has
    /// refused the patch twice, naming multiplayer explicitly, and refused it even as an
    /// off-by-default option; the fork that carries it tells users not to report bugs with it
    /// enabled, and warns it may be risky in multiplayer. The engine's own built-in default is
    /// off, so writing True was an active opt-in for every game, not stock behaviour.
    ///
    /// It was on for every game from 0.3.0, arriving as a trailing clause in a commit about sync
    /// modes, and it has never been measured to help here: 16 alternated Unigine Heaven runs
    /// through d9vk on an M1 Pro gave −0.1%, p = 0.43. Turn it on per game with a recipe
    /// dxvkconfig step if a title ever demonstrates a win.
    public var dxvkAsync: Bool = false
    /// Route the game's DLSS requests through the active Metal renderer's extension bridge.
    public var dlssEnabled: Bool = false
    /// Cap the frame rate (0 = uncapped). Applied per renderer (DXVK_FRAME_RATE / DXMT_CONFIG).
    public var fpsCap: Int = 0
    /// frame generation multiplier; 1 disables it
    public var frameGen: Int = 1
    /// adaptive pacing: fill display slots per source frame, the multiplier is the cap
    public var frameGenAdaptive: Bool = false
    /// flow estimation resolution as a percentage of the frame, 25 to 100
    public var frameGenFlowScale: Int = 100
    /// lossless scaling's performance shader set: cheaper, lower quality
    public var frameGenPerformance: Bool = false
    /// force FIFO on wrapped swapchains. Off lets the game's own present mode through, so
    /// presentation can exceed the refresh rate; only useful above 60 Hz, and it can tear.
    public var frameGenForceVsync: Bool = true
    /// Map the Mac Command keys to Windows Ctrl, so Cmd+C/Cmd+V/Cmd+A do what a Mac user expects
    /// inside Windows apps. Wine's default leaves Command as Alt, which is why pasting into Steam
    /// beeps instead of pasting. Option is mapped to Alt alongside it — without that, mapping both
    /// Command keys leaves no way to send Alt at all (winemac.drv warns about exactly this).
    public var commandIsControl: Bool = true
    /// The commandIsControl value last mirrored into the prefix registry. Bottles created before
    /// this setting existed carry nil, so the first launch after updating applies it — otherwise a
    /// user would have to know to press Repair, which is exactly the discoverability problem this
    /// setting exists to fix.
    public var commandIsControlSynced: Bool?
    /// Windows UI scale as a DPI value (LogPixels): 96 = 100% (1x), up to 240 = 250%. Above 96 the
    /// Mac driver switches to native Retina pixels so the scaled UI stays crisp. Applied to the prefix
    /// registry on change. Supersedes the old on/off retinaMode (which was just 96 / 192).
    public var dpiScale: Int = 96
    /// Native Retina pixels at 100% as well. Above 100% they are always on; at 100% they are off
    /// unless this is set, because every Windows app then draws at half size. A game whose own
    /// interface grows with the Windows scaling wants exactly that: the display's full pixel count
    /// with nothing scaled up (a player at 2294x1490 found even 125% too big, 2026-09-29).
    public var retinaAt100: Bool = false
    /// Extra WINEDLLOVERRIDES entries, e.g. "version=n,b" for Cyber Engine Tweaks. Appended to
    /// whatever the renderer sets, semicolon separated.
    public var dllOverrides: String = ""
    /// Per-app DXVK options (exe → key/value), set by recipe `dxvkconfig` steps and rendered
    /// into dxvk.conf at every DXVK launch. Data-driven successor to hardcoded [exe] sections.
    public var dxvkAppConfig: [String: [String: String]] = [:]
    /// The dllOverrides value last mirrored into the prefix registry. The env var only reaches
    /// process trees Highball spawns itself; a game started by an already-running Steam client
    /// inherits Steam's environment from before the setting changed and never sees it
    /// (issues #22/#25). Launches re-mirror when this differs from dllOverrides.
    public var dllOverridesSynced: String?
    /// What WineRunner.syncEngineAppDefaults last wrote into the prefix (engine id plus its
    /// per-executable defaults), so a launch on the same engine skips the registry and an engine
    /// change or a manifest update rewrites.
    public var engineAppDefaultsSynced: String?
    /// Game files stay inside the environment: the user's Documents is a real folder under
    /// drive_c instead of a link to the macOS Documents (which is what wineboot makes, and why
    /// Dark Souls' or the Sims' save folders land in ~/Documents, discussion #157). Off keeps the
    /// link. Applied to the prefix by `UserFolders`; the saves go with the environment when it
    /// is deleted, and the delete confirmation says so.
    public var keepFilesInside: Bool = false
    /// The drive letters Highball linked to external Mac drives (see `MacDrives`). A drive that is
    /// away keeps its letter here, so it comes back the same and Steam finds its library again.
    public var externalDrives: [MacDrives.Mapping] = []
    public var environment: [String: String] = [:]
    /// Variables a game's recipe sets for that one game's launches, keyed by the recipe's id (the
    /// db row's id). A recipe's environment step used to land in `environment` and reach every
    /// program in the bottle: the Sims recipe's MVK_SHADOW_IMPORT=1 then broke DXVK's Direct3D 9
    /// for every other game on the Wine 11 engines (highball#198). Merged into the launch after
    /// `environment`, for the game the recipe is for and nothing else.
    public var gameEnvironment: [String: [String: String]] = [:]
    /// Modes set by game recipes in this bottle, keyed by database id like gameEnvironment.
    /// The player's own per-game choices live separately in LibraryStore.
    public var gameRenderers: [String: Renderer] = [:]
    public var pins: [Pin] = []
    public var recipes: [String] = []
    public var created: Date = Date()

    enum CodingKeys: String, CodingKey { case formatVersion, name, engineID, renderer, rendererExplicit, heldBackRenderer, windowsVersion, sync, metalHUD, advertiseAVX, dxvkAsync, dlssEnabled, fpsCap, frameGen, frameGenAdaptive, frameGenFlowScale, frameGenPerformance, frameGenForceVsync, commandIsControl, commandIsControlSynced, dpiScale, retinaAt100, dllOverrides, dxvkAppConfig, dllOverridesSynced, engineAppDefaultsSynced, keepFilesInside, externalDrives, environment, gameEnvironment, gameRenderers, pins, recipes, created }

    /// The variables `gameID`'s recipe scoped to it; empty for a game without any, or with no id.
    public func environment(forGame gameID: String?) -> [String: String] {
        gameID.flatMap { gameEnvironment[$0] } ?? [:]
    }

    /// The launch and Steam restart check use the same request. The player's game and
    /// program choices both take priority over a mode supplied by a recipe.
    public func launchRenderer(for entry: GameDBEntry?, requested: Renderer? = nil,
                               gameOverride: Renderer? = nil, pin: Renderer? = nil) -> Renderer? {
        // A program with its own mode sets the recipe's aside, and its mode is not made a request:
        // it reaches Renderer.choose as a pin, as it did before recipes had modes, and the launch
        // keeps it (Pin.launching(with: nil)). As a request it stopped the Direct3D 12 take-over,
        // so a program set to DXVK that only has Direct3D 12 launched on DXVK (highball#138, #139).
        let recipeMode = pin == nil ? entry.flatMap { gameRenderers[$0.id] } : nil
        return Renderer.launchRequest(requested: requested, gameOverride: gameOverride ?? recipeMode,
                                      nativeVulkan: entry?.nativeVulkan == true)
    }

    /// Automatic in the Graphics mode picker: the database decides per game again, and the mode a recipe's renderer
    /// steps asked for while the environment's own mode held them back becomes the environment's, as they would have
    /// set it.
    public mutating func useAutomaticRenderer() {
        rendererExplicit = false
        if let held = heldBackRenderer { renderer = held }
        heldBackRenderer = nil
    }

    /// Every variable name a launch in this bottle can carry beyond the engine's own: the
    /// bottle-wide ones and every game's scoped ones. A running Steam client started for one game
    /// carries that game's variables, and the next game must not inherit them, so the restart
    /// rule compares all of these names, not only the bottle-wide ones.
    public var customEnvironmentKeys: [String] {
        Array(Set(environment.keys).union(gameEnvironment.values.flatMap(\.keys)))
    }

    public init(name: String, engineID: String) {
        self.name = name
        self.engineID = engineID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 1
        name = try c.decode(String.self, forKey: .name)
        engineID = try c.decode(String.self, forKey: .engineID)
        renderer = try c.decodeIfPresent(Renderer.self, forKey: .renderer) ?? .dxmt
        rendererExplicit = try c.decodeIfPresent(Bool.self, forKey: .rendererExplicit) ?? false
        heldBackRenderer = try c.decodeIfPresent(Renderer.self, forKey: .heldBackRenderer)
        dxvkAppConfig = try c.decodeIfPresent([String: [String: String]].self, forKey: .dxvkAppConfig) ?? [:]
        windowsVersion = try c.decodeIfPresent(WindowsVersion.self, forKey: .windowsVersion) ?? .win10
        sync = try c.decodeIfPresent(SyncMode.self, forKey: .sync) ?? .msync
        metalHUD = try c.decodeIfPresent(Bool.self, forKey: .metalHUD) ?? false
        advertiseAVX = try c.decodeIfPresent(Bool.self, forKey: .advertiseAVX) ?? false
        dxvkAsync = try c.decodeIfPresent(Bool.self, forKey: .dxvkAsync) ?? false
        dlssEnabled = try c.decodeIfPresent(Bool.self, forKey: .dlssEnabled) ?? false
        fpsCap = try c.decodeIfPresent(Int.self, forKey: .fpsCap) ?? 0
        let decodedFrameGen = try c.decodeIfPresent(Int.self, forKey: .frameGen) ?? 1
        frameGen = (1...4).contains(decodedFrameGen) ? decodedFrameGen : 1
        frameGenAdaptive = try c.decodeIfPresent(Bool.self, forKey: .frameGenAdaptive) ?? false
        let decodedFlow = try c.decodeIfPresent(Int.self, forKey: .frameGenFlowScale) ?? 100
        frameGenFlowScale = (25...100).contains(decodedFlow) ? decodedFlow : 100
        frameGenPerformance = try c.decodeIfPresent(Bool.self, forKey: .frameGenPerformance) ?? false
        frameGenForceVsync = try c.decodeIfPresent(Bool.self, forKey: .frameGenForceVsync) ?? true
        // dpiScale supersedes the old retinaMode toggle (on == 200% == LogPixels 192).
        if let dpi = try c.decodeIfPresent(Int.self, forKey: .dpiScale) {
            dpiScale = dpi
        } else {
            let legacyRetina = (try? decoder.container(keyedBy: LegacyCodingKeys.self)
                .decodeIfPresent(Bool.self, forKey: .retinaMode)) ?? nil
            dpiScale = legacyRetina == true ? 192 : 96
        }
        retinaAt100 = try c.decodeIfPresent(Bool.self, forKey: .retinaAt100) ?? false
        dllOverrides = try c.decodeIfPresent(String.self, forKey: .dllOverrides) ?? ""
        dllOverridesSynced = try c.decodeIfPresent(String.self, forKey: .dllOverridesSynced)
        engineAppDefaultsSynced = try c.decodeIfPresent(String.self, forKey: .engineAppDefaultsSynced)
        keepFilesInside = try c.decodeIfPresent(Bool.self, forKey: .keepFilesInside) ?? false
        externalDrives = try c.decodeIfPresent([MacDrives.Mapping].self, forKey: .externalDrives) ?? []
        commandIsControl = try c.decodeIfPresent(Bool.self, forKey: .commandIsControl) ?? true
        commandIsControlSynced = try c.decodeIfPresent(Bool.self, forKey: .commandIsControlSynced)
        environment = try c.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        gameEnvironment = try c.decodeIfPresent([String: [String: String]].self, forKey: .gameEnvironment) ?? [:]
        gameRenderers = try c.decodeIfPresent([String: Renderer].self, forKey: .gameRenderers) ?? [:]
        pins = try c.decodeIfPresent([Pin].self, forKey: .pins) ?? []
        recipes = try c.decodeIfPresent([String].self, forKey: .recipes) ?? []
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()

        // Every bottle written before format 2 carries dxvkAsync: true because that was the
        // default, not because anyone chose it — there is no explicit-choice flag for it the way
        // rendererExplicit exists for the renderer. Switch those off once and stamp the version,
        // so a user who deliberately turns it back on keeps it.
        if formatVersion < 2 {
            dxvkAsync = false
            formatVersion = 2
            needsSave = true
        }
        // Before 0.7.x the Steam recipe wrote WINEMSYNC=0/WINEESYNC=0 into the bottle-wide
        // environment; since 2d3fd64 they belong to the Steam pin's own launch and the bottle
        // runs msync for games. Bottles set up before that kept the two lines, which silently
        // turned msync off for every game while the Synchronization picker said msync (found on
        // the maintainer's own bottle, 2026-09-04). Drop exactly that stale pair once.
        if formatVersion < 3 {
            if environment["WINEMSYNC"] == "0", environment["WINEESYNC"] == "0" {
                environment.removeValue(forKey: "WINEMSYNC")
                environment.removeValue(forKey: "WINEESYNC")
            }
            formatVersion = 3
            needsSave = true
        }
    }

    /// Legacy key for migrating pre-dpiScale bottles that stored `retinaMode`.
    fileprivate enum LegacyCodingKeys: String, CodingKey { case retinaMode }
}

public struct Bottle: Sendable {
    public let url: URL
    public var settings: BottleSettings

    public var name: String { settings.name }
    public var driveC: URL { url.appending(path: "drive_c", directoryHint: .isDirectory) }
    public var settingsURL: URL { url.appending(path: "bottle.json") }

    public init(url: URL, settings: BottleSettings) {
        self.url = url
        self.settings = settings
    }

    private static func readableSettingsURL(in url: URL) -> URL {
        let modern = url.appending(path: "bottle.json")
        return FileManager.default.fileExists(atPath: modern.path) ? modern : url.appending(path: "gin.json")
    }

    public static func load(_ url: URL) throws -> Bottle {
        let data = try Data(contentsOf: readableSettingsURL(in: url))
        let settings = try JSONDecoder.highball.decode(BottleSettings.self, from: data)
        return Bottle(url: url, settings: settings)
    }

    public func save() throws {
        var data = try JSONEncoder.highball.encode(settings)
        let source = Self.readableSettingsURL(in: url)
        if FileManager.default.fileExists(atPath: source.path) {
            guard let previous = try JSONSerialization.jsonObject(with: Data(contentsOf: source)) as? [String: Any] else {
                throw HighballError.invalid("Expected a JSON object in \(source.lastPathComponent)")
            }
            // Carry over only keys this version doesn't own. A cleared optional or migrated key stays gone.
            let extra = previous.filter { BottleSettings.CodingKeys(rawValue: $0.key) == nil &&
                BottleSettings.LegacyCodingKeys(rawValue: $0.key) == nil }
            if !extra.isEmpty {
                guard var current = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw HighballError.invalid("Expected bottle settings to encode as a JSON object")
                }
                current.merge(extra) { known, _ in known }
                data = try JSONSerialization.data(withJSONObject: current, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            }
        }
        try data.write(to: settingsURL, options: .atomic)
    }

    /// Environment for running something in this bottle: engine base + bottle settings + renderer + extras.
    /// Keys ending in `+` are appended to an existing value with `:` (paths) or `;` (WINEDLLOVERRIDES).
    /// The renderer a launch will actually use. `requested` (a per-launch or per-program choice)
    /// is strict: when the engine cannot run it, the error says why and what to do. The bottle's
    /// own setting (`requested == nil`) degrades instead, to the best mode the engine can run,
    /// with a note for the log and the person: a setting is a preference, and a preference must
    /// never leave an environment where nothing starts (#61: a recipe had set D3DMetal on a
    /// bottle whose engine had no licence accepted for it, and every launch died before Wine).
    public func effectiveRenderer(requested: Renderer?, engine: InstalledEngine) throws -> (renderer: Renderer, note: String?) {
        if let requested {
            if let why = requested.unavailableReason(in: engine) { throw HighballError.missing(why) }
            return (requested, nil)
        }
        let wanted = settings.renderer
        guard let why = wanted.unavailableReason(in: engine) else { return (wanted, nil) }
        let instead = Renderer.fallback(for: wanted, in: engine)
        return (instead, "running with \(Renderer.displayName(instead)) instead of \(Renderer.displayName(wanted)): \(why)")
    }

    /// lossless scaling app id
    public static let losslessScalingAppID = 993090

    /// resolve native paths and wine drive mappings
    private func frameGenPath(_ path: String) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        let pieces = path.replacingOccurrences(of: "\\", with: "/").split(separator: ":", maxSplits: 1)
        if pieces.count == 2, pieces[0].count == 1 {
            let drive = String(pieces[0]).lowercased()
            if drive == "c" || drive == "z" { return resolve(windowsPath: path) }
            return url.appending(path: "dosdevices/\(drive):")
                .appending(path: String(pieces[1]).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
                .resolvingSymlinksInPath()
        }
        return URL(fileURLWithPath: path, relativeTo: url).standardizedFileURL
    }

    private func frameGenFile(_ url: URL) -> Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            && FileManager.default.isReadableFile(atPath: url.path)
    }

    public var losslessScalingDLL: URL? { losslessScalingDLL(environment: settings.environment) }

    private func losslessScalingDLL(environment: [String: String]) -> URL? {
        if let override = environment["LSFGM_DLL_PATH"], !override.isEmpty {
            let dll = frameGenPath(override)
            return frameGenFile(dll) ? dll : nil
        }
        if let root = SteamLibrary.steamRoot(of: self) {
            var libraries = [root]
            // check secondary steam libraries
            if let text = try? String(contentsOf: root.appending(path: "steamapps/libraryfolders.vdf"), encoding: .utf8) {
                let pattern = #/"path"\s+"((?:\\.|[^"\\])*)"/#
                for match in text.matches(of: pattern) {
                    let path = String(match.1).replacingOccurrences(of: #"\\"#, with: #"\"#)
                        .replacingOccurrences(of: #"\""#, with: "\"")
                    libraries.append(frameGenPath(path))
                }
            }
            for library in libraries {
                let dll = Self.losslessScalingDLL(inLibrary: library)
                if frameGenFile(dll) { return dll }
            }
        }
        // The DLL is bought on Steam, but it is read as a plain file: a copy installed in another
        // bottle works just as well. Without this an Epic-only or GOG-only bottle cannot use frame
        // generation even though the user owns Lossless Scaling one bottle over.
        return siblingLosslessScalingDLL()
    }

    /// Path where the shader DLL would sit inside one Steam library directory, whatever the
    /// install folder is named. Says nothing about whether the file is there.
    private static func losslessScalingDLL(inLibrary library: URL) -> URL {
        let manifest = library.appending(path: "steamapps/appmanifest_\(Self.losslessScalingAppID).acf")
        let dir = SteamLibrary.parseManifest(manifest)?.installdir ?? "Lossless Scaling"
        return library.appending(path: "steamapps/common/\(dir)/lsfg-vk.dll")
    }

    /// Default Steam library of every other bottle beside this one. Secondary libraries are not
    /// followed there: their paths are Windows paths that only that bottle's drives can resolve.
    /// Sorted by name so two bottles holding the DLL always resolve to the same one, whatever
    /// order the filesystem reports.
    private func siblingLosslessScalingDLL() -> URL? {
        let parent = url.deletingLastPathComponent()
        let others = (try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for other in others.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where other.standardizedFileURL != url.standardizedFileURL {
            guard let root = SteamLibrary.steamRoot(driveC: other.appending(path: "drive_c")) else { continue }
            let dll = Self.losslessScalingDLL(inLibrary: root)
            if frameGenFile(dll) { return dll }
        }
        return nil
    }

    public enum FrameGenStatus: Equatable, Sendable {
        case off
        /// requested for this launch; runtime fallback is still possible
        case active(multiplier: Int)
        case unavailable(String)
    }

    /// derive status from the final launch environment
    public func frameGenStatus(engine: InstalledEngine,
                               environment: [String: String]? = nil) -> FrameGenStatus {
        frameGenStatus(shim: engine.resolveLsfgShimDir(), environment: environment)
    }

    /// same, with the shim directory already resolved, so a view can pass a cached one
    public func frameGenStatus(shim shimDir: URL?,
                               environment: [String: String]? = nil) -> FrameGenStatus {
        guard settings.frameGen > 1 else { return .off }
        let env = environment ?? settings.environment
        if let reason = env["HB_LSFG_UNAVAILABLE"] { return .unavailable(reason) }
        guard (1...4).contains(settings.frameGen),
              let multiplier = Int(env["LSFGM_MULTIPLIER"] ?? String(settings.frameGen)),
              (1...4).contains(multiplier) else {
            return .unavailable("Frame generation requires a multiplier from 1 to 4.")
        }
        if multiplier == 1 || env["DISABLE_LSFGM"] != nil { return .off }
        guard let shim = shimDir else {
            return .unavailable("This engine has no usable frame generation component. Build or install the component for this engine.")
        }
        if let path = env["LSFGM_MOLTENVK"], !path.isEmpty {
            let driver = frameGenPath(path)
            guard driver.lastPathComponent != "libMoltenVK.dylib", frameGenFile(driver),
                  driver.resolvingSymlinksInPath() != shim.appending(path: "libMoltenVK.dylib").resolvingSymlinksInPath() else {
                return .unavailable("The real MoltenVK override is unusable. Use a readable driver with a different filename from libMoltenVK.dylib.")
            }
        }
        guard losslessScalingDLL(environment: env) != nil else {
            if let override = env["LSFGM_DLL_PATH"], !override.isEmpty {
                return .unavailable("The shader DLL override is not a readable file. Correct LSFGM_DLL_PATH or remove the override.")
            }
            return .unavailable("Install Lossless Scaling from Steam in any environment and select its lsfg-vk beta branch (Properties → Betas), or point LSFGM_DLL_PATH at its lsfg-vk.dll.")
        }
        return .active(multiplier: multiplier)
    }

    /// The pin a running program belongs to, by folder: a program whose Windows path lies under
    /// a pinned program's folder (Steam's steamwebhelper.exe under Program Files (x86)\Steam) is
    /// launched by that pin or by something the pin started, so it carries the pin's
    /// environment, not the environment's defaults (the Steam pin forces sync off for its
    /// browser). Pure without `driveC`; `argv0` is the Windows path as the process reports it.
    /// With `driveC`, a pin's folder is the one it runs from: the Steam recipe's pin names
    /// Program Files (x86)\Steam and runs from Program Files\Steam when Steam's installer put it
    /// there (`Pin.launchURL`, highball#695). Every other pin's folder is its path's, as without.
    /// The first of `pins(owning:)`.
    public static func pin(owning argv0: String, in pins: [Pin], driveC: URL? = nil) -> Pin? {
        Self.pins(owning: argv0, in: pins, driveC: driveC).first
    }

    /// Every pin that can have started a running program, in pin order: the pins of the program itself when there are
    /// any, else those with the longest folder that holds it. Several pins share a folder (Steam's pin and one added
    /// by hand on its uninstall.exe), and a helper there (steamwebhelper.exe) can come from any of them, so
    /// `bottle ps` judges it against each. Comparing the whole path's length instead let the uninstaller pin (39
    /// characters) own steam.exe over the Steam pin (35), and `bottle ps` printed a false MISMATCH because it judged
    /// Steam against the environment's sync instead of the pin's (found 2026-12-26 in the #989 end-to-end check).
    public static func pins(owning argv0: String, in pins: [Pin], driveC: URL? = nil) -> [Pin] {
        let norm = { (p: String) -> String in p.replacingOccurrences(of: "\\", with: "/").lowercased() }
        let program = norm(argv0)
        let runsFrom = { (pin: Pin) -> String in
            guard let driveC, !pin.path.hasPrefix("/") else { return pin.path }
            let url = pin.launchURL(driveC: driveC)
            return url == driveC.appending(path: pin.path) ? pin.path : Pin.storagePath(for: url, driveC: driveC)
        }
        let owners = pins.compactMap { pin -> (pin: Pin, exact: Bool, folder: Int)? in
            let path = norm(runsFrom(pin))
            let parts = path.split(separator: "/")
            let folder = parts.dropLast().joined(separator: "/")
            guard !folder.isEmpty, program.contains("/" + folder + "/") else { return nil }
            // The program itself, from a drive's root: C:\..., \\?\C:\..., Z:\ for a pin on a Mac path, or the Mac path
            // that `highball run` starts (.../drive_c/...). A pin path that only ends another program's path is not it.
            let whole = parts.joined(separator: "/")
            let exact = path.hasPrefix("/")
                ? program == "/" + whole || program.hasSuffix(":/" + whole)
                : program.hasSuffix(":/" + whole) || program.hasSuffix("/drive_c/" + whole)
            return (pin, exact, folder.count)
        }
        let own = owners.filter(\.exact)
        if !own.isEmpty { return own.map(\.pin) }
        guard let deepest = owners.map(\.folder).max() else { return [] }
        return owners.filter { $0.folder == deepest }.map(\.pin)
    }

    public func environment(engine: InstalledEngine, renderer: Renderer? = nil, extra: [String: String] = [:]) throws -> [String: String] {
        let effective = try effectiveRenderer(requested: renderer, engine: engine).renderer
        var env = engine.baseEnvironment()
        env["WINEPREFIX"] = url.path
        env["WINEDEBUG"] = "fixme-all"
        // Explicit 0s matter: Steam's CEF webhelper hangs under msync/esync on Wine 10 (see recipes/launchers/steam.json).
        switch settings.sync {
        case .none: env["WINEMSYNC"] = "0"; env["WINEESYNC"] = "0"
        case .esync: env["WINEESYNC"] = "1"; env["WINEMSYNC"] = "0"
        case .msync: env["WINEMSYNC"] = "1"; env["WINEESYNC"] = "0"
        }
        if settings.metalHUD { env["MTL_HUD_ENABLED"] = "1" }
        // Rosetta's switch: on an arm64 engine x86 code runs through FEX and nothing reads it.
        if settings.advertiseAVX, engine.manifest.requiresRosetta { env["ROSETTA_ADVERTISE_AVX"] = "1" }
        // OpenGL games that ask for a 3.2+ core context without the forward-compatible bit get NULL
        // from Wine's Mac driver ("OS X only supports forward-compatible 3.2+ contexts") and crash
        // on the first GL call. macOS makes every 3.2+ core context forward-compatible anyway, so the
        // CrossOver switch the engine's winemac.so carries adds the bit for them (Tomb Raider IV-VI
        // Remastered, highball#136). It touches nothing that succeeded before.
        env["CX_FWD_COMPAT_GL_CTX"] = "1"
        // MoltenVK prints its whole extension list, about 160 lines, at info level each time a
        // process makes a Vulkan instance, and a Steam launch makes dozens. The end of the log,
        // where a crash lands, was more of that list, so the reports' digests and the logs players
        // paste ended before the failure (highball#486, #490, #492, Portal 2 on Discord). Warnings
        // and errors stay, our patches' markers among them, and a level the engine or the player
        // sets wins.
        if env["MVK_CONFIG_LOG_LEVEL"] == nil { env["MVK_CONFIG_LOG_LEVEL"] = "2" }
        let r = effective
        // The async toggle travels in the generated dxvk.conf, NOT the DXVK_ASYNC env var:
        // the async fork reads `env == "1" || config.enableAsync`, so an env 1 can never be
        // overridden for a single game, while the conf's [csgo.exe] section can (issue #21).
        // WineRunner writes the file before each dxvk launch.
        // Every renderer but wined3d now reaches DXVK's d3d9 (see withD9VK), so the config and
        // the per-process log must follow it. Gating these on `== .dxvk` left D3D9 titles on a
        // dxmt or d3dmetal bottle running DXVK with no per-game profile and no log at all.
        if r != .wined3d {
            env["DXVK_CONFIG_FILE"] = Self.dxvkConfigWindowsPath
            // DXVK also writes a per-process <exe>_d3d9.log naming the backend, the config it
            // read and the device it got. Pointing it inside the bottle gives Highball the one
            // artifact that survives a game started by a launcher client Highball did not spawn —
            // the case where the game has no wine log of its own at all (issue #21).
            env["DXVK_LOG_PATH"] = Self.dxvkLogWindowsPath
            // DXMT writes the same kind of per-process file when asked; it is the one artifact
            // that says which Direct3D implementation actually served a process (Wine's load
            // trace names overlay builtins by their Windows path, so it cannot tell).
            env["DXMT_LOG_PATH"] = Self.dxvkLogWindowsPath
        }
        if settings.fpsCap > 0 {
            switch r {
            case .dxvk: env["DXVK_FRAME_RATE"] = String(settings.fpsCap)
            case .vkd3d: env["DXVK_FRAME_RATE"] = String(settings.fpsCap); env["VKD3D_FRAME_RATE"] = String(settings.fpsCap)
            case .dxmt: env["DXMT_CONFIG"] = "d3d11.preferredMaxFrameRate=\(settings.fpsCap);"
            case .d3dmetal:
                env["DXMT_CONFIG"] = "d3d11.preferredMaxFrameRate=\(settings.fpsCap);" // 32-bit titles on d3dmetal run on dxmt
                // D3DMetal reads its own cap (D3DMetal 4, the GPTK 4 engines; earlier builds ignore
                // it). Without it the cap never reached a 64-bit game in this mode.
                env["D3DM_MAX_FPS"] = String(settings.fpsCap)
            default: break
            }
            // A limiter alone reaches the panel unevenly: it sleeps to the period but nothing aligns
            // the present to vsync, so a frame that finishes past a boundary shows after 3 vsyncs and
            // the next after 1. Measured on a GPU-bound game capped at 30 on a 60 Hz panel: 74% of the
            // displayed intervals were 2 vsyncs and the interval changed 36% of the time; with Metal
            // holding each frame for the cap's slot (the arm64 engines' MoltenVK patch 0017, the same
            // change in Mesa's Metal WSI) it is 98% and 1.5%. Only a cap that divides the refresh rate
            // has a slot: Metal rounds the minimum up to the next vsync, so 45 on 60 Hz would become 30.
            if r == .dxvk || r == .vkd3d, Self.displayRefreshRate() % settings.fpsCap == 0 {
                env["HB_PRESENT_PACE_FPS"] = String(settings.fpsCap)
            }
        }
        // Wine's menu builder writes .lnk shortcuts and app bundles onto the macOS Desktop and
        // into ~/Applications for every installer that asks. Sikarugir's engines leave the
        // program out; the CrossOver-tree engine ships it, and three launcher installers put
        // shortcuts on the Desktop during its first day of testing (2026-09-04). Off everywhere:
        // a bottle's programs belong in Highball's library, not on the user's Desktop.
        // merge prepends, and Wine's last entry for a DLL wins, so Highball's default goes in
        // after the bottle's own overrides to end up first in the string: a user who lists
        // winemenubuilder.exe themselves gets their way.
        if !settings.dllOverrides.isEmpty { merge(&env, ["WINEDLLOVERRIDES+": settings.dllOverrides]) }
        merge(&env, ["WINEDLLOVERRIDES+": "winemenubuilder.exe=d"])
        merge(&env, settings.environment)
        // The renderer's own variables are defaults (a declared feature level and shader model,
        // the relax switches, its cache path): a value the bottle's environment carries, set by
        // the player or a recipe, keeps its say. Only the "+" entries compose. The first launch
        // of Microsoft Flight Simulator 2024 through the app had its Shader Model 6_7 replaced by
        // the vkd3d route's 6_6 this way (2026-10-15).
        merge(&env, try effective.environment(engine: engine).filter { key, _ in key.hasSuffix("+") || settings.environment[key] == nil })
        merge(&env, extra)
        // A game's recipe or the player may set DXMT_CONFIG too, a GPU identity for instance
        // (GTA V falls back to 800x600 on an Apple GPU, highball-db#72), and the merges above
        // replaced the frame cap's. DXMT reads ";"-separated settings, so both apply.
        if settings.fpsCap > 0, r == .dxmt || r == .d3dmetal, let config = env["DXMT_CONFIG"], !config.contains("d3d11.preferredMaxFrameRate=") {
            env["DXMT_CONFIG"] = (config.isEmpty || config.hasSuffix(";") ? config : config + ";") + "d3d11.preferredMaxFrameRate=\(settings.fpsCap);"
        }
        // CrossOver's DLSS switch enables the renderer's NVIDIA extension bridge. DXMT ships
        // its DLLs under their normal names; Apple's D3DMetal bridge is named nvngx-on-metalfx
        // and is exposed as nvngx.dll in this bottle at launch (see prepareDLSSBridge).
        // Gate the environment by the effective renderer, including per-game overrides.
        if settings.dlssEnabled, supportsDLSS(engine: engine, renderer: r) {
            switch r {
            case .dxmt:
                env["DXMT_ENABLE_NVEXT"] = "1"
                merge(&env, ["WINEDLLOVERRIDES+": "nvapi64,nvngx=n,b"])
            case .d3dmetal:
                env["D3DM_ENABLE_METALFX"] = "1"
                // The bridge's unix half has to be found under the core's name too (_nvngx), so the
                // aliases are on the DLL path whenever the switch is on. D3DMetal writes this folder into
                // the registry as NGX's core location (see prepareDLSSBridge).
                merge(&env, ["WINEDLLPATH_PREPEND+": url.appending(path: ".highball-dlss/wine").path])
                env["D3DM_NVNGX_PATH"] = Self.ngxCoreWindowsDir
                merge(&env, ["WINEDLLOVERRIDES+": "nvapi64,nvngx=n,b"])
            default:
                break
            }
        }
        // apply frame generation after all overrides
        env.removeValue(forKey: "HB_LSFG_UNAVAILABLE")
        let shimDir = engine.resolveLsfgShimDir()
        let frameGeneration = frameGenStatus(shim: shimDir, environment: env)
        if case .active(let multiplier) = frameGeneration,
           let shim = shimDir, let dll = losslessScalingDLL(environment: env) {
            let existing = (env["DYLD_LIBRARY_PATH"] ?? "").split(separator: ":").map(String.init)
            env["DYLD_LIBRARY_PATH"] = ([shim.path] + existing.filter { $0 != shim.path }).joined(separator: ":")
            // every renderer gets the same dylib inserted: metal renderers to hook CAMetalLayer, the rest for OpenGL games
            let dylib = shim.appending(path: "libMoltenVK.dylib").path
            let inserted = (env["DYLD_INSERT_LIBRARIES"] ?? "").split(separator: ":").map(String.init)
            env["DYLD_INSERT_LIBRARIES"] = ([dylib] + inserted.filter { $0 != dylib }).joined(separator: ":")
            switch r {
            case .dxmt, .d3dmetal:
                env["LSFGM_METAL"] = "1"
                env.removeValue(forKey: "LSFGM_OPENGL")
            case .wined3d:
                env.removeValue(forKey: "LSFGM_METAL")
                env["LSFGM_OPENGL"] = "1"
            case .dxvk, .vkd3d:
                env.removeValue(forKey: "LSFGM_METAL")
                env["LSFGM_OPENGL"] = "1"
            }
            env["LSFGM_MOLTENVK"] = env["LSFGM_MOLTENVK"].flatMap { $0.isEmpty ? nil : frameGenPath($0).path }
                ?? shim.appending(path: InstalledEngine.lsfgRealDriverName).path
            env["LSFGM_ENV"] = "1"
            env["LSFGM_MULTIPLIER"] = String(multiplier)
            env["LSFGM_DLL_PATH"] = dll.path
            if env["LSFGM_PACING_MODE"] == nil { env["LSFGM_PACING_MODE"] = settings.frameGenAdaptive ? "adaptive" : "vsync" }
            if env["LSFGM_FLOW_SCALE"] == nil, settings.frameGenFlowScale < 100 { env["LSFGM_FLOW_SCALE"] = String(format: "%.2f", Double(settings.frameGenFlowScale) / 100) }
            if env["LSFGM_PERFORMANCE_MODE"] == nil, settings.frameGenPerformance { env["LSFGM_PERFORMANCE_MODE"] = "1" }
            if env["LSFGM_OVERRIDE_PRESENT_MODE"] == nil, !settings.frameGenForceVsync { env["LSFGM_OVERRIDE_PRESENT_MODE"] = "0" }
            if env["LSFGM_LOG_FILE"] == nil { env["LSFGM_LOG_FILE"] = dxvkLogURL.appending(path: "lsfg-metal.log").path }
        } else {
            env.removeValue(forKey: "LSFGM_ENV")
            env.removeValue(forKey: "LSFGM_PROFILE")
            env.removeValue(forKey: "LSFGM_METAL")
            env.removeValue(forKey: "LSFGM_OPENGL")
            // keep unavailable settings disabled
            env["DISABLE_LSFGM"] = "1"
            if case .unavailable(let reason) = frameGeneration { env["HB_LSFG_UNAVAILABLE"] = reason }
        }
        // Wine's Mac audio driver let the device pull its whole buffer at once, 10.7 ms at 48 kHz,
        // more than a game that keeps one 10 ms period queued has, and played the shortfall as
        // silence: 324 dropouts in two minutes of Counter-Strike 2's menu (highball#127, Deadlock
        // #187). An engine that ships libhbaudiobuf.dylib gets it inserted into Wine's processes,
        // where it caps the audio unit's buffer at 5 ms. Since 20261008 it also limits a float mix
        // that goes over full scale, as the last stage of Windows' audio engine does, where the Mac
        // would clip it (Paperback, highball-db#349). Builds after 20261008 cap microphones the same
        // way, where Wine dropped 32 frames a period (highball#350), and run Wine's per-stream audio
        // clock in real time, which a busy Mac otherwise woke late (highball#444), and move a game
        // to the Mac's output when it changes (highball#460). HB_AUDIOBUF=0 in an environment's
        // variables leaves the library out, HB_AUDIOLIMIT=0 keeps it without the limiter,
        // HB_AUDIORT=0 without the real-time clock, HB_AUDIOFOLLOW=0 without the move.
        if let lib = engine.audioBufferLibrary, env["HB_AUDIOBUF"] != "0" {
            let inserted = (env["DYLD_INSERT_LIBRARIES"] ?? "").split(separator: ":").map(String.init)
            env["DYLD_INSERT_LIBRARIES"] = ([lib.path] + inserted.filter { $0 != lib.path }).joined(separator: ":")
        }
        // Old 32-bit games do their maths on the x87 unit, which Rosetta runs slowly. A game's recipe
        // asks for athei's x87sidecar with HB_X87SIDECAR=1, and it applies only where the engine
        // ships the sidecar and runs under Rosetta. Never on for everything: the sidecar relies on
        // how Rosetta lays out its translations, and checks that at each start (highball#165).
        env.removeValue(forKey: "ROSETTA_X87_PATH")
        if env["HB_X87SIDECAR"] == "1", engine.manifest.requiresRosetta, let sidecar = engine.x87Sidecar {
            env["ROSETTA_X87_PATH"] = sidecar.path
        }
        // A recipe's value can depend on this Mac (a video memory budget from its memory), and an engine's or a recipe's
        // on this environment (a driver's shader cache kept inside it, and gone with it). A recipe can also name a file
        // of the environment's engine with ${frameworks} and ${renderers}, as a manifest's baseEnv does: Diablo II:
        // Resurrected needs Wine to load D3DMetal's libd3dshared.dylib (highball#371), which sits in each engine's own
        // folder.
        let frameworks = engine.frameworksDir.path, renderers = engine.renderersDir.path
        return env.mapValues {
            MacVariables.expand($0).replacingOccurrences(of: "${environment}", with: url.path)
                .replacingOccurrences(of: "${frameworks}", with: frameworks)
                .replacingOccurrences(of: "${renderers}", with: renderers)
        }
    }

    /// The renderer-specific bridge files that make the DLSS switch actionable in this engine.
    public func supportsDLSS(engine: InstalledEngine, renderer: Renderer? = nil) -> Bool {
        let selected = renderer ?? settings.renderer
        guard let dir = engine.rendererDir(selected.rawValue) else { return false }
        switch selected {
        case .dxmt:
            return FileManager.default.fileExists(atPath: dir.appending(path: "wine/\(engine.manifest.pe64LibDir)/nvngx.dll").path)
        case .d3dmetal:
            let windows = ["nvngx.dll", "nvngx-on-metalfx.dll"].contains {
                FileManager.default.fileExists(atPath: dir.appending(path: "wine/\(engine.manifest.pe64LibDir)/\($0)").path)
            }
            let unix = ["nvngx.so", "nvngx-on-metalfx.so"].contains {
                FileManager.default.fileExists(atPath: dir.appending(path: "wine/\(engine.manifest.unixLibDir)/\($0)").path)
            }
            return windows && unix
        default:
            return false
        }
    }

    /// Where NGX finds its core, as Windows sees it and on disk. A real file has to sit there: NGX checks
    /// the Authenticode signature of the file at the path it loads, and Wine's system32 has only an
    /// unsigned placeholder for a builtin DLL. D3DMetal reads D3DM_NVNGX_PATH (129 characters at most)
    /// and writes it to HKLM\SOFTWARE\NVIDIA Corporation\Global\NGXCore\FullPath.
    public static let ngxCoreWindowsDir = #"C:\highball\ngx"#
    public var ngxCoreDir: URL { driveC.appending(path: "highball/ngx", directoryHint: .isDirectory) }

    /// Windows path of the generated DXVK config inside the prefix.
    public static let dxvkConfigWindowsPath = #"C:\highball\dxvk.conf"#
    /// Unix location of the same file.
    public var dxvkConfigURL: URL { driveC.appending(path: "highball/dxvk.conf") }

    /// Where the vkd3d mode keeps vkd3d-proton's pipeline caches, as Windows sees it and on disk.
    public static let vkd3dCacheWindowsRoot = "C:\\highball\\cache\\vkd3d"
    public var vkd3dCacheRoot: URL { driveC.appending(path: "highball/cache/vkd3d", directoryHint: .isDirectory) }

    /// Makes the cache folder a launch's environment names, when it is one of Highball's, and
    /// removes the folders other engine builds left beside it. A path a recipe set elsewhere is
    /// left alone.
    public func prepareVkd3dCache(environment env: [String: String]) {
        let prefix = Self.vkd3dCacheWindowsRoot + "\\"
        guard let path = env["VKD3D_SHADER_CACHE_PATH"], path.hasPrefix(prefix) else { return }
        let key = String(path.dropFirst(prefix.count))
        guard !key.isEmpty, !key.contains("\\"), !key.contains("/") else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: vkd3dCacheRoot.appending(path: key), withIntermediateDirectories: true)
        for old in (try? fm.contentsOfDirectory(atPath: vkd3dCacheRoot.path)) ?? [] where old != key {
            try? fm.removeItem(at: vkd3dCacheRoot.appending(path: old))
        }
    }
    /// Frames per second of the main display, for the frame cap's pacing; CoreGraphics reports 0 for
    /// some built-in panels, taken as 60. Tests replace it.
    nonisolated(unsafe) public static var displayRefreshRate: () -> Int = {
        let rate = CGDisplayCopyDisplayMode(CGMainDisplayID())?.refreshRate ?? 0
        return rate > 0 ? Int(rate.rounded()) : 60
    }
    /// Windows path DXVK writes its per-process logs to, and its Unix location.
    public static let dxvkLogWindowsPath = #"C:\highball\logs"#
    public var dxvkLogURL: URL { driveC.appending(path: "highball/logs") }

    /// Contents of the per-bottle dxvk.conf. The global line carries the bottle's async
    /// toggle. The [csgo.exe] section is the issue #21 profile: legacy CS:GO (32-bit D3D9)
    /// froze at map-load "Initializing game data" on defaults. Async compile off there
    /// (the d9vk fork's own wrapper never enables async; the first map load's pipeline
    /// burst is exactly the freeze point), 2 GB reported texture memory (DXVK's standard
    /// 32-bit address-space mitigation, cf. its built-in Vampire profile), and a Radeon
    /// device id to pair with the AMD vendor id DXVK's built-in csgo profile already
    /// forces. Later lines win, so the section must follow the global.
    ///
    /// Two of those three are unvalidated, and the device id's stated reason was wrong.
    /// It read "so the game's dxsupport.cfg picks a concrete GPU profile instead of
    /// unknown-device failsafe". 0x73BF is a 2019 Navi part; in the only Source
    /// dxsupport.cfg on hand (Portal's, which knows no id above 0x9715) it falls into
    /// `"ATI Unknown"` — VendorID 0x1002, MinDeviceID 0x0000, MaxDeviceID 0xffff,
    /// MakeMeLast 1 — which IS the failsafe bucket, the opposite of the claim. CS:GO
    /// ships its own newer dxsupport.cfg that may well know the part, and nobody has
    /// checked, so the honest status is unverified rather than disproven. The 2 GB cap
    /// has never been validated either: measured on an M1 Pro, a Source D3D9 map load
    /// took 11.1 s with and without it. Both stay because they are individually
    /// defensible, not because they are known to help. Do not restate the old rationale.
    static let csgoFallback = ["dxvk.enableAsync": "False", "d3d9.maxAvailableMemory": "2048",
                               "d3d9.customDeviceId": "73BF"]

    /// The generated conf as a launch header quotes it: without the comment lines, and without
    /// the [csgo.exe] section when it is only the fallback above, which is the same in every
    /// environment and made a player ask why their World of Warships log mentioned CS:GO
    /// (Discord, 2026-10-01). A section a recipe set or changed stays, since that is per-game.
    public static func dxvkConfigHeaderLines(_ conf: String) -> [String] {
        let fallbackLines = csgoFallback.map { "\($0.key) = \($0.value)" }.sorted()
        var out: [String] = []
        var section: [String] = []   // the section being read, its [name] line first
        func flush() {
            if !(section.first == "[csgo.exe]" && section.dropFirst().sorted() == fallbackLines) { out += section }
            section = []
        }
        for raw in conf.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") { flush(); section = [line]; continue }
            if section.isEmpty { out.append(line) } else { section.append(line) }
        }
        flush()
        return out
    }

    public static func dxvkConfig(async: Bool, appConfig: [String: [String: String]] = [:]) -> String {
        // FALLBACK, kept deliberately (do not delete yet): legacy CS:GO can only be started
        // from Steam's own launch-option chooser, so it never passes the app's Play-gate and a
        // bottle without the counter-strike-2 recipe still needs these values. Re-confirmed
        // 2026-08-30: even with the csgo_legacy beta branch selected, `steam -applaunch 730`
        // starts cs2.exe, because -applaunch cannot answer the chooser ("LaunchApp waiting for
        // user response" in Steam's own log) and takes the default option.
        // NOTE: async is NOT the cause of the #21 map-load freeze. The logs show this config
        // reaching csgo.exe exactly as designed and the game froze anyway. These values stay
        // because each is individually sound, not because they fixed it. The same knowledge
        // (recipe dxvkconfig step); recipe-set values OVERRIDE this fallback. Remove after
        // a deprecation window once recipe coverage is the norm.
        var merged = appConfig
        merged["csgo.exe"] = csgoFallback.merging(merged["csgo.exe"] ?? [:]) { _, recipe in recipe }

        var out = """
        # Written by Highball before each DXVK launch — edits here are overwritten.
        # The bottle's "DXVK async shader compilation" toggle sets the global line;
        # per-app sections come from recipe dxvkconfig steps (plus the csgo fallback).
        dxvk.enableAsync = \(async ? "True" : "False")

        """
        for exe in merged.keys.sorted() {
            out += "\n[\(exe)]\n"
            for key in merged[exe]!.keys.sorted() {
                out += "\(key) = \(merged[exe]![key]!)\n"
            }
        }
        return out
    }

    /// Writes the generated dxvk.conf into the prefix (idempotent, compare-then-write).
    public func writeDxvkConfig() throws {
        let dir = dxvkConfigURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // DXVK only writes its per-process log if the directory exists.
        try FileManager.default.createDirectory(at: dxvkLogURL, withIntermediateDirectories: true)
        let appConfig = settings.dxvkAppConfig.mapValues { $0.mapValues { MacVariables.expand($0) } }
        let content = Self.dxvkConfig(async: settings.dxvkAsync, appConfig: appConfig)
        if (try? String(contentsOf: dxvkConfigURL, encoding: .utf8)) != content {
            try content.write(to: dxvkConfigURL, atomically: true, encoding: .utf8)
        }
    }

    /// Apple's GPTK ships the MetalFX NGX bridge under its descriptive filename. Wine looks
    /// for the standard nvngx module name, so expose aliases inside this bottle (never the shared
    /// engine or Windows system32). The aliases are only put on the DLL search path when the
    /// setting is enabled and D3DMetal is the effective renderer.
    ///
    /// Games that reach DLSS through NVIDIA Streamline load NGX's core, _nvngx.dll, from the folder
    /// the registry names, and refuse a file without a valid signature there. Wine's system32 holds
    /// only an unsigned placeholder for a builtin DLL, so NGX failed ("failed to load NGXCore") and
    /// Streamline dropped DLSS from the game's menu (Forza Horizon 6, 2026-10-20). The bridge Apple
    /// signs is linked into ngxCoreDir as nvngx.dll and _nvngx.dll, and its unix half is aliased as
    /// _nvngx.so, the name Wine looks for when the core loads.
    public func prepareDLSSBridge(engine: InstalledEngine, renderer: Renderer) throws {
        guard settings.dlssEnabled, renderer == .d3dmetal,
              supportsDLSS(engine: engine, renderer: renderer),
              let dir = engine.rendererDir("d3dmetal") else { return }
        let pe = engine.manifest.pe64LibDir, unix = engine.manifest.unixLibDir
        let fm = FileManager.default
        func bridge(_ libDir: String, _ ext: String) throws -> URL {
            let direct = dir.appending(path: "wine/\(libDir)/nvngx.\(ext)")
            if fm.fileExists(atPath: direct.path) { return direct }
            let renamed = dir.appending(path: "wine/\(libDir)/nvngx-on-metalfx.\(ext)")
            guard fm.fileExists(atPath: renamed.path) else { throw HighballError.missing("D3DMetal's DLSS-to-MetalFX bridge (nvngx-on-metalfx)") }
            return renamed
        }
        let windows = try bridge(pe, "dll"), unixLib = try bridge(unix, "so")
        let wineDir = url.appending(path: ".highball-dlss/wine", directoryHint: .isDirectory)
        var links: [(URL, URL)] = [
            (wineDir.appending(path: "\(pe)/_nvngx.dll"), windows), (wineDir.appending(path: "\(unix)/_nvngx.so"), unixLib),
            (ngxCoreDir.appending(path: "nvngx.dll"), windows), (ngxCoreDir.appending(path: "_nvngx.dll"), windows),
        ]
        if windows.lastPathComponent != "nvngx.dll" { links.append((wineDir.appending(path: "\(pe)/nvngx.dll"), windows)) }
        if unixLib.lastPathComponent != "nvngx.so" { links.append((wineDir.appending(path: "\(unix)/nvngx.so"), unixLib)) }
        for (link, target) in links { try Self.symlink(link, to: target) }
    }

    /// Points link at target, replacing whatever is there unless it already points there.
    static func symlink(_ link: URL, to target: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let existing = try? fm.destinationOfSymbolicLink(atPath: link.path),
           URL(fileURLWithPath: existing, relativeTo: link.deletingLastPathComponent()).standardizedFileURL == target.standardizedFileURL {
            return
        }
        if fm.fileExists(atPath: link.path) || (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil {
            try fm.removeItem(at: link)
        }
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
    }

    private func merge(_ env: inout [String: String], _ add: [String: String]) {
        for (k, v) in add {
            if k.hasSuffix("+") {
                let key = String(k.dropLast())
                let sep = key == "WINEDLLOVERRIDES" ? ";" : ":"
                env[key] = [v, env[key]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: sep)
            } else {
                env[k] = v
            }
        }
    }

    /// Convert a Windows path like `C:\Program Files (x86)\Steam\steam.exe` to a file URL inside the bottle.
    public func resolve(windowsPath: String) -> URL {
        var p = windowsPath
        if p.lowercased().hasPrefix("z:") {
            // Wine maps Z:\ to the unix root — hand back the real absolute path.
            let rest = String(p.dropFirst(2)).replacingOccurrences(of: "\\", with: "/")
            return URL(fileURLWithPath: rest.isEmpty ? "/" : rest)
        }
        if p.lowercased().hasPrefix("c:") { p = String(p.dropFirst(2)) }
        p = p.replacingOccurrences(of: "\\", with: "/")
        if p.hasPrefix("/") { p.removeFirst() }
        // C:\Program Files (x86)\Steam\steam.exe reaches a Steam its installer put in Program Files
        // (highball#695). Every other path is drive_c's as written.
        return SteamLibrary.resolve(p, driveC: driveC)
    }
}

extension JSONEncoder {
    static var highball: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var highball: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

public extension Renderer {
    /// The mode a launch runs with, most specific choice first: the caller's (the D3DMetal ask's
    /// "play with the other mode"), the game's own override, the database row unless the
    /// environment's mode is an explicit choice, a pinned program's own, then the environment's.
    /// A native-Vulkan title ignores rows and overrides: no Direct3D layer draws it, so the
    /// environment's mode is as good as any (#44).
    static func choose(requested: Renderer?, gameOverride: Renderer?, row: Renderer?, environmentExplicit: Bool,
                       pin: Renderer?, environment: Renderer, nativeVulkan: Bool = false) -> Renderer {
        if nativeVulkan { return requested ?? environment }
        return requested ?? gameOverride ?? (environmentExplicit ? nil : row) ?? pin ?? environment
    }

    /// What a Play asks the launch for, before rows, pins and the environment are weighed: the
    /// caller's mode, else the game's own override (none for a native-Vulkan title, as in
    /// `choose`). The override has to travel with the launch as a request. Until 2026-09-30 it
    /// only fed the licence check, so the launch fell back to the row or the environment and
    /// restarted Steam to match that: a game set to DXMT ran on DXVK with no word said
    /// (highball-db#195, Kingdom Hearts), ever since per-game modes existed.
    static func launchRequest(requested: Renderer?, gameOverride: Renderer?, nativeVulkan: Bool = false) -> Renderer? {
        requested ?? (nativeVulkan ? nil : gameOverride)
    }
}
