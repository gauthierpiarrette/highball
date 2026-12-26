import Foundation

/// Whether a running Steam client can serve a launch, or has to be cold-started first.
///
/// `steam -applaunch` only forwards to a client that is already running, and the game then
/// inherits that client's environment, not the launch's: a Steam window opened from the tile
/// runs with sync off (its CEF workaround) and with whatever renderer the bottle had at the
/// time, so a game launched from the library afterwards would run without msync, or under the
/// wrong renderer, while its log header claims otherwise (UX plan 0.6, issue #54).
public enum SteamRestart {
    static let customEnvironmentKeysMarker = "HIGHBALL_STEAM_CUSTOM_ENV_KEYS"

    static func encodeCustomEnvironmentKeys(_ keys: [String], in environment: [String: String]) -> String? {
        let supplied = Set(keys.filter { $0 != customEnvironmentKeysMarker && environment[$0] != nil })
        guard !supplied.isEmpty,
              let data = try? JSONEncoder().encode(supplied.sorted()) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Pure: why the running client (environment `live`) cannot serve a launch that needs
    /// `wanted`, in words for the log, or nil when it can. The renderer overlay path, the sync mode
    /// and the inherited per-process toggles matter; everything else in the environment is per-launch noise.
    /// Per-process settings the game inherits from the client and cannot change afterwards.
    static let inherited: [(String, String)] = [("ROSETTA_ADVERTISE_AVX", "AVX advertised"), ("MTL_HUD_ENABLED", "the Metal HUD"),
                                                ("CX_FWD_COMPAT_GL_CTX", "forward-compatible OpenGL contexts")]

    /// The mode Steam's own window starts in, when it is not the one the shortcut would give it.
    /// Steam's browser helpers cannot present under D3DMetal: its windows exist and stay black
    /// (Wine 11 with D3DMetal 3, 2026-09-13, and with D3DMetal 4 on r18, 2026-10-05, measured), so a
    /// player who set the environment to D3DMetal for a DirectX 12 game could not sign in or install
    /// it (highball#268). DXMT draws the window on both engine lines. A mode set on the Steam
    /// shortcut itself is the player's and stands. Play still gets the game's mode: a client that
    /// differs is restarted before the launch (`restartSteamIfMismatched`).
    public static func windowRenderer(shortcut: Renderer?, environment: Renderer, dxmtRuns: Bool) -> Renderer? {
        guard shortcut == nil, environment == .d3dmetal, dxmtRuns else { return nil }
        return .dxmt
    }

    /// The mode Steam's window opens with: DXMT in place of D3DMetal when `windowRenderer` says so,
    /// otherwise the shortcut's own mode, otherwise the environment's.
    public static func windowMode(shortcut: Renderer?, environment: Renderer, dxmtRuns: Bool) -> Renderer {
        windowRenderer(shortcut: shortcut, environment: environment, dxmtRuns: dxmtRuns) ?? shortcut ?? environment
    }

    /// Whether opening Steam's window should restart the running client first: a game's Play started
    /// it with D3DMetal, so its window is black, while the window opens with `window`. Show then
    /// brought back a black square that only deleting the environment cleared (highball#416, Wine 11
    /// on an M5 Pro). The game's mode can come from its own settings or its database row in an
    /// environment set to DXMT, so the environment's mode says nothing here: Steam's browser then
    /// answered "steamwebhelper is not responding" at every Show (highball#529, #565). The caller
    /// checks that no game is running.
    public static func windowNeedsRestart(live: [String: String], window: Renderer) -> Bool {
        window != .d3dmetal && rendererName(ofLive: live) == Renderer.d3dmetal.rawValue
    }

    /// How Steam's window starts when no client runs in the environment.
    public enum WindowStart: Equatable {
        /// As any program starts: the environment's sync is already off.
        case asIs
        /// Steam starts with sync off. With `stop` the environment stops first, so its server
        /// starts again with Steam. Without it no server runs, and Steam's start makes a new one.
        case syncOff(stop: Bool)
        /// A program runs in the environment, so its server stays and Steam joins it with its sync.
        case joinsRunningProgram
    }

    /// Pure: how Steam's window starts with no client running. Steam's browser hangs under msync
    /// and esync, and Wine fixes the mode when the environment's server starts, so opening the
    /// window stops the environment and starts Steam with sync off. Without a look at what ran,
    /// that stop ended a game started from its own shortcut, from GOG or Epic, or an installer
    /// (highball#862), so it now happens only where nothing but Wine's plumbing runs. With a
    /// program running, Steam joins the server as it is, since a window that hangs is better than
    /// a game lost. With no server at all there is nothing to stop, and Steam's start makes a
    /// server with sync off whatever else is found in the environment (a shell in its folder, a
    /// process left over from a crash). `liveSync` is the running server's sync, nil when unknown.
    /// A server already running without sync gives Steam what it needs, so there is nothing to tell.
    public static func windowStart(sync: SyncMode, idle: Bool, serverRuns: Bool, liveSync: SyncMode?) -> WindowStart {
        guard sync != SyncMode.none else { return .asIs }
        if idle { return .syncOff(stop: true) }
        guard serverRuns else { return .syncOff(stop: false) }
        return liveSync == SyncMode.none ? .asIs : .joinsRunningProgram
    }

    /// Whether the processes leave an environment idle once the Steam client's own are set
    /// aside (`ProcessTable.isIdle`), the `idle` `windowStart` takes. Steam's web helpers can
    /// outlive the client by a moment, after `stopSteam` too. They work in Steam's folder, so
    /// `ProcessTable.isIdle` counts them as a program, and a window restarted from D3DMetal would
    /// then open under msync. They are Steam's own, not something a person started, and the cold
    /// start always ended them with the environment.
    ///
    /// `prefix` and `serverDirectory` come in `ProcessTable.canonical` form, and the working
    /// directories are put in that form before they are compared, as `ProcessTable.isIdle(prefix:)`
    /// does. The kernel reports a working directory with every link resolved, the server's as
    /// `/private/tmp/.wine-501/...`, while the canonical server directory reads `/tmp/.wine-501/...`,
    /// so compared as reported a running server would count as a program. Canonical form resolves
    /// links on disk, so a directory that no longer exists keeps the form it was given and counts
    /// as a program, the side that stops nothing.
    static func isIdle(apartFromClient processes: [ProcessFacts], prefix: String, serverDirectory: String?) -> Bool {
        let others = processes.filter { !isClientProcess(argv0: $0.arguments.first ?? "") }
        return ProcessTable.isIdle(workingDirectories: others.compactMap(\.workingDirectory).map(ProcessTable.canonical),
                                   prefix: prefix, serverDirectory: serverDirectory)
    }

    /// `isIdle(apartFromClient:)` for what runs in `prefix` now, with the prefix and the server
    /// directory put in canonical form as the app passes them. The server directory is an
    /// argument so a test can stand a process in a folder of its own rather than in Wine's.
    static func isIdleApartFromClient(inPrefix prefix: URL, serverDirectory: URL?) -> Bool {
        isIdle(apartFromClient: ProcessTable.facts(ofPrefix: prefix), prefix: ProcessTable.canonical(prefix.path),
               serverDirectory: serverDirectory.map { ProcessTable.canonical($0.path) })
    }

    /// What became of the running client before a launch.
    public enum Outcome: Equatable {
        /// No client runs; the launch cold-starts one with its own environment.
        case noClient
        /// The running client serves the launch as asked.
        case serves
        /// The client was cold-restarted; why, for the log.
        case restarted(String)
        /// The client does not match but a game is still open in the environment, so it stays,
        /// and the launch gets the client's stack. `live` names the client's renderer.
        case kept(String, live: String)
    }

    /// The renderer a running client was started with, read off its overlay path: each entry is
    /// `<...>/<renderer>/wine`, under `frameworks/renderer/` or `renderers/`. "wined3d" when it
    /// has no overlay. The d9vk entry rides along with every renderer and names none.
    /// Whether a prefix process belongs to the Steam client itself: the client, its browser
    /// helpers, its service and its overlay. Games the client started are not in this list,
    /// which is the point: stopping the client must never take a running game with it.
    public static func isClientProcess(argv0: String) -> Bool {
        let name = argv0.replacingOccurrences(of: "\\", with: "/").lowercased().split(separator: "/").last.map(String.init) ?? ""
        return ["steam.exe", "steamwebhelper.exe", "steamservice.exe", "steamerrorreporter.exe", "steamerrorreporter64.exe", "gameoverlayui.exe"].contains(name)
    }

    /// "off", or the multiplier ("2x"). Pacing, flow scale and the rest still count as a
    /// difference in `reason`; the words only name the multiplier.
    static func frameGenerationName(of env: [String: String]) -> String {
        guard let m = env["LSFGM_MULTIPLIER"], m != "1" else { return "off" }
        return "\(m)x"
    }

    public static func rendererName(ofLive env: [String: String]) -> String {
        let dirs = (env["WINEDLLPATH_PREPEND"] ?? "").split(separator: ":").compactMap { entry -> String? in
            let parts = entry.split(separator: "/")
            return parts.count >= 2 && parts.last == "wine" ? String(parts[parts.count - 2]) : nil
        }
        for name in ["d3dmetal", "dxmt", "vkd3d", "dxvk"] where dirs.contains(name) { return name }
        return "wined3d"
    }

    /// `custom` names the variables the environment sets on its own, from its settings or a
    /// recipe; each one the game inherits from the client, so a value that differs from the
    /// client's restarts it too (highball#136: CX_FWD_COMPAT_GL_CTX set while Steam ran, and
    /// -applaunch handed the game to the old client without it).
    public static func reason(live: [String: String], wanted: [String: String], wantedRenderer: String, custom: [String] = []) -> String? {
        var reasons: [String] = []
        if live["WINEDLLPATH_PREPEND"] != wanted["WINEDLLPATH_PREPEND"] {
            reasons.append("it runs with a different renderer than \(wantedRenderer)")
        }
        let liveSync = SyncMode(environment: live), wantedSync = SyncMode(environment: wanted)
        if liveSync != wantedSync {
            reasons.append("it runs with sync \(liveSync.rawValue) and the game wants \(wantedSync.rawValue)")
        }
        // Rosetta reads these at process start and the game inherits them from the client, so a
        // toggle flipped while the client runs would otherwise never reach the game while the
        // settings page says it is on (highball-db#48, Hogwarts Legacy crashed on the "AVX" run).
        for (key, what) in inherited where (live[key] == "1") != (wanted[key] == "1") {
            reasons.append("it runs with \(what) \(live[key] == "1" ? "on" : "off") and the game wants it \(wanted[key] == "1" ? "on" : "off")")
        }
        // Wine re-executes a 32-bit program through the x87 sidecar when it starts, and the game
        // inherits the variable from the client.
        if live["ROSETTA_X87_PATH"] != wanted["ROSETTA_X87_PATH"] {
            reasons.append("it runs with the x87 sidecar \(live["ROSETTA_X87_PATH"] == nil ? "off" : "on") and the game wants it \(wanted["ROSETTA_X87_PATH"] == nil ? "off" : "on")")
        }
        // Frame generation is a family of LSFGM_ variables the shim reads when the game starts,
        // so a toggle flipped while the client runs would otherwise leave the game where the
        // client was (highball#109 follow-up). Any difference in the family restarts the client.
        let liveFrameGen = live.filter { $0.key.hasPrefix("LSFGM_") }, wantedFrameGen = wanted.filter { $0.key.hasPrefix("LSFGM_") }
        if liveFrameGen != wantedFrameGen {
            reasons.append("it runs with frame generation \(frameGenerationName(of: live)) and the game wants \(frameGenerationName(of: wanted))")
        }
        // A library inserted into Wine's processes (the audio buffer fix, highball#127) loads when a
        // process starts and the game inherits it from the client, so a client started without it
        // would hand the game a launch without it.
        if SteamLoopback.clientLibraries(live["DYLD_INSERT_LIBRARIES"]) != SteamLoopback.clientLibraries(wanted["DYLD_INSERT_LIBRARIES"]) {
            reasons.append("it runs with different inserted libraries than the game wants")
        }
        // The game inherits the client's DLL overrides too, and two of their sources are not in
        // `custom`: the environment's DLL overrides field and a recipe's dllOverride steps. So
        // winhttp=n,b added while Steam ran never reached the game, and a mod loader sitting
        // beside the exe was skipped (highball#172). A renderer change restarts the client above
        // and changes this string with it, so it is only named when it differs on its own.
        if live["WINEDLLPATH_PREPEND"] == wanted["WINEDLLPATH_PREPEND"],
           live["WINEDLLOVERRIDES"] != wanted["WINEDLLOVERRIDES"] {
            reasons.append("it runs with different DLL overrides than the game wants")
        }
        // A set: a game's scoped variable arrives both in the bottle's list and in the launch's
        // extra names, and one difference is one reason.
        let previous = live[customEnvironmentKeysMarker].flatMap {
            try? JSONDecoder().decode([String].self, from: Data($0.utf8))
        } ?? []
        // Compare inserted libraries only above, even if the player set them.
        // The loopback switch applies only when a new server starts.
        let excluded = [customEnvironmentKeysMarker, "WINEDLLOVERRIDES", "DYLD_INSERT_LIBRARIES", "HB_STEAM_LOOPBACK"]
        for key in Set(custom + previous).subtracting(excluded).sorted() where !inherited.contains(where: { $0.0 == key }) && live[key] != wanted[key] {
            switch (live[key], wanted[key]) {
            case (nil, let want?): reasons.append("it runs without \(key)=\(want)")
            case (let have?, nil): reasons.append("it runs with \(key)=\(have) and the game does not set it")
            case (let have?, let want?): reasons.append("it runs with \(key)=\(have) and the game wants \(want)")
            case (nil, nil): break
            }
        }
        return reasons.isEmpty ? nil : reasons.joined(separator: "; ")
    }
}

extension WineRunner {
    private static func steamClients(in prefixes: [URL]) -> [URL: [ProcessTable.Match]] {
        ProcessTable.matchingProcesses(in: prefixes) { $0.map(isSteamExecutable) == true }
    }

    /// Match Steam clients by command line. Static so the app can poll every bottle without resolving engines.
    public static func runningSteamPrefixes(in prefixes: [URL]) -> Set<URL> {
        Set(steamClients(in: prefixes).keys)
    }

    public static func steamIsRunning(inPrefix prefix: URL) -> Bool {
        runningSteamPrefixes(in: [prefix]).contains(prefix)
    }

    /// The environment of the bottle's running Steam client, nil when none runs (or the
    /// kernel would not show it, which it does for Wine's processes).
    public func runningSteamEnvironment() -> [String: String]? {
        Self.steamClients(in: [bottle.url])[bottle.url]?.first?.environment
    }

    /// Whether a Steam game is running in the bottle: a prefix process working inside a
    /// steamapps/common folder. Sessions the app started are a subset; a game launched from
    /// the Steam window itself counts too. Steam's own programs do not: Wine moves a process
    /// into a folder it lists, so Steam reading a game's folder worked there for a moment and
    /// could keep a client with the wrong environment or refuse Quit (SessionWatch.isSteamGameProcess).
    public func steamGameIsRunning() -> Bool {
        ProcessTable.facts(ofPrefix: bottle.url).contains(where: SessionWatch.isSteamGameProcess)
    }

    /// Whether nothing but Wine's plumbing and what is left of a Steam client runs in the bottle,
    /// so Steam's window may stop the environment to start without sync (`SteamRestart.windowStart`).
    public func isIdleApartFromSteamClient() -> Bool {
        SteamRestart.isIdleApartFromClient(inPrefix: bottle.url, serverDirectory: ProcessTable.serverDirectory(forPrefix: bottle.url))
    }

    /// Whether the running Steam client can serve a launch with `renderer`, restarting it when
    /// it cannot (see `SteamRestart`), so the launch that follows starts a fresh client with the
    /// right environment. Never while a game runs in the bottle (`mayRestart` false, or a prefix
    /// process working in a game folder): a wrong environment beats killing someone's game. That
    /// case comes back as `.kept` so the caller can say so; silently launching under the client's
    /// stack cost highball-db#48 six rounds, the game ran on DXMT while every log said D3DMetal.
    public func restartSteamIfMismatched(renderer: Renderer?, extraEnvironment: [String: String] = [:], mayRestart: Bool = true) async throws -> SteamRestart.Outcome {
        guard let live = runningSteamEnvironment() else { return .noClient }
        let wanted = try bottle.environment(engine: engine, renderer: renderer, extra: extraEnvironment)
        // Every game's scoped variables count, not only this game's: a client started for the
        // Sims carries MVK_SHADOW_IMPORT=1, and the next game must not inherit it (highball#198).
        guard let why = SteamRestart.reason(live: live, wanted: wanted,
                                            wantedRenderer: (renderer ?? bottle.settings.renderer).rawValue,
                                            custom: bottle.settings.customEnvironmentKeys + Array(extraEnvironment.keys)) else { return .serves }
        if !mayRestart || steamGameIsRunning() { return .kept(why, live: SteamRestart.rendererName(ofLive: live)) }
        try await stopSteam()
        return .restarted(why)
    }

    /// Stops the Steam client and nothing else. Until 2026-09-18 this killed the whole
    /// wineserver, which took every other program running in the environment down with the
    /// client (highball#152: launching a second program ended the first). Steam's own
    /// `-shutdown` closes the client cleanly; when it does not go within thirty seconds, its
    /// processes alone are signalled. Games and other programs keep running throughout.
    /// With no client running there is nothing to stop: `steam.exe -shutdown` would boot a whole
    /// client, web helper and all, only to close it again, 15 to 45 seconds on every first Play
    /// with a fix that changes the launch environment (measured on an M4, 2026-10-06).
    public func stopSteam() async throws {
        guard steamIsRunning() else { return }
        let steam = SteamLibrary.steamExecutable(of: bottle)
        _ = try? await run([steam.path, "-shutdown"], renderer: nil, label: "steam-shutdown")
        for _ in 0..<300 where runningSteamEnvironment() != nil { try await Task.sleep(for: .milliseconds(100)) }
        guard runningSteamEnvironment() != nil else { return }
        let clientPIDs = ProcessTable.processes(ofPrefix: bottle.url).filter { pid in
            guard let first = ProcessTable.commandLineAndEnvironment(of: pid)?.arguments.first else { return false }
            return SteamRestart.isClientProcess(argv0: first)
        }
        for pid in clientPIDs { Darwin.kill(pid, SIGTERM) }
        for _ in 0..<50 where runningSteamEnvironment() != nil { try await Task.sleep(for: .milliseconds(100)) }
        for pid in clientPIDs where Darwin.kill(pid, 0) == 0 { Darwin.kill(pid, SIGKILL) }
        for _ in 0..<20 where runningSteamEnvironment() != nil { try await Task.sleep(for: .milliseconds(100)) }
    }
}
