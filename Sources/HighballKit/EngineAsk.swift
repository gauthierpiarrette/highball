import Foundation

// MARK: - An engine a recipe needs (#60)

extension GamePageCopy {
    /// "Wine 11.0 (CrossOver 26.3 tree, …) + DXMT …" → "Wine 11.0".
    public static func shortEngineName(_ m: EngineManifest) -> String {
        String(m.displayName.prefix { $0 != "(" && $0 != "+" }).trimmingCharacters(in: .whitespaces)
    }

    /// The engine an ask names for an environment on `current`: its short name ("Wine 11.0"), with its revision
    /// ("Wine 11.0 r36") when the environment's engine is another revision of the same line. Without it a player on r34,
    /// r35 or r37 was told Drunken Goddess Reflux needs the Wine 11.0 engine, the one they run (2026-12-25). Another
    /// line with the same short name gets its full display name, so the native arm64 line's KosmicKrisp revisions do not
    /// read as revisions of the player's own line.
    public static func engineName(_ m: EngineManifest, besides current: EngineManifest?) -> String {
        let short = shortEngineName(m)
        guard let current, current.id != m.id, shortEngineName(current) == short else { return short }
        guard let line = EngineManifest.line(of: m.id), line == EngineManifest.line(of: current.id) else { return m.displayName }
        return "\(short) \(revisionName(m))"
    }

    /// What the display name of the engine an ask names adds after its revision ("D3DMetal 4.0 beta 3" in "Wine 11.0
    /// (CrossOver 26.3) r36, D3DMetal 4.0 beta 3"), when the environment's engine is another revision of the same line
    /// and its own display name does not carry it: r35 and r37 have D3DMetal 3, so it is what they lack. Nil otherwise,
    /// as on r34, which has it too.
    public static func engineDifference(_ m: EngineManifest, besides current: EngineManifest?) -> String? {
        guard let current, current.id != m.id, let line = EngineManifest.line(of: m.id), line == EngineManifest.line(of: current.id),
              let range = m.displayName.range(of: " \(revisionName(m)), ") else { return nil }
        let extra = m.displayName[range.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !extra.isEmpty, !current.displayName.contains(extra) else { return nil }
        return extra
    }

    /// One sentence on what the engine an ask names has and the environment's does not (engineDifference), empty otherwise.
    static func differenceNote(_ m: EngineManifest, besides current: EngineManifest?) -> String {
        guard let current, let extra = engineDifference(m, besides: current) else { return "" }
        return " " + String(format: L10n.translate("Unlike this environment's %@, %@ comes with %@."), revisionName(current), revisionName(m), extra)
    }

    /// The engine ask's title, naming the engine its message names (engineName): the one an environment that already
    /// fits is on (`existing`), else the one the ask sets up.
    public static func engineAskTitle(recipe: Recipe, manifest: EngineManifest, current: EngineManifest?,
                                      existing: EngineManifest? = nil) -> String {
        String(format: L10n.translate("%@ needs the %@ engine"), recipe.title, engineName(existing ?? manifest, besides: current))
    }

    /// True when the recipe records a run (lastVerified) that matches the engine an ask names as `name`. The asks say
    /// "verified on" only then, and "set up for" otherwise: Drunken Goddess Reflux's recipe was written before anyone ran
    /// the game on r36 (2026-12-25). A name with a revision in it holds only for a run on that very manifest, since the
    /// offer is the newest revision that carries the pin (Recipe.engineToOffer), not the one the game ran on: Forza
    /// Horizon 6 was verified on r18 and an environment on r35 is offered r36. The engine of a run is the first word of
    /// its engine field ("x64-crossover26.3-r18 (Wine 11 with patches ...)"). A short name ("Wine 11.0") counts any run.
    static func isVerified(_ recipe: Recipe, on m: EngineManifest, named name: String) -> Bool {
        guard let run = recipe.lastVerified else { return false }
        return name == shortEngineName(m) || run.engine.split(separator: " ").first.map(String.init) == m.id
    }

    public static func downloadSize(_ m: EngineManifest) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(m.downloadBytes), countStyle: .file)
    }

    /// The fix names an engine this build does not ship: the database moved ahead of the app.
    public static func updateAsk(recipe: Recipe, engineID: String, canPlay: Bool) -> String {
        let play = canPlay ? " " + L10n.translate("You can also play without the fix, as before.") : ""
        return String(format: L10n.translate("%@'s fix runs on the %@ engine, and this version of Highball does not ship it yet. Check for Updates gets the version that does.%@"),
                      recipe.title, engineID, play)
    }

    /// `others` is how many other programs the environment has installed (Steam games and added
    /// programs): moving the environment moves them all onto the engine, which a player found out
    /// the hard way when an old revision could not show Steam's window (highball#262).
    /// `existing` names an environment already on that engine and whether the game is installed
    /// in it; the ask then offers it first (highball-db#318).
    /// `canMove` is false when the environment's engine is of another architecture than the
    /// recipe's (EngineStore.sameArch): only a new environment is offered then.
    /// `carriesGame` is true when the game installed in this environment can come along to a new one as an APFS
    /// clone (SteamGameCarryOver): no second download, no extra disk. `memoryMB` is this Mac's memory, checked
    /// against the recipe's minMemoryGB. `current` is the manifest of the environment's engine, which names the
    /// engine's revision and what it adds when both share a line (engineName, engineDifference). `existingEngine` is
    /// the manifest of the engine `existing` is on, any that satisfies the pin and not always the one offered, so its
    /// sentence names that engine.
    public static func engineAsk(recipe: Recipe, manifest: EngineManifest, installed: Bool, others: Int,
                          existing: (name: String, holdsGame: Bool)? = nil, canMove: Bool = true,
                          carriesGame: Bool = false, memoryMB: Int = Machine.memoryMB, current: EngineManifest? = nil,
                          existingEngine: EngineManifest? = nil) -> String {
        let name = engineName(manifest, besides: current)
        guard let existing else {
            guard canMove else {
                return engineAskOtherArch(recipe: recipe, manifest: manifest, name: name, installed: installed, carriesGame: carriesGame)
                    + memoryNote(recipe: recipe, memoryMB: memoryMB)
            }
            return engineAskBody(recipe: recipe, manifest: manifest, name: name, installed: installed, others: others, carriesGame: carriesGame)
                + differenceNote(manifest, besides: current) + memoryNote(recipe: recipe, memoryMB: memoryMB)
        }
        // Without the manifest of the fitting environment's engine, its short name, as before: never a revision it may not be on.
        let fitName = existingEngine.map { engineName($0, besides: current) } ?? shortEngineName(manifest)
        return (existing.holdsGame
            ? String(format: L10n.translate("'%@' is already on the %@ engine and has the game installed, so it plays there. This environment stays as it is."), existing.name, fitName)
            : carriesGame
            ? String(format: L10n.translate("'%@' is already on the %@ engine. Using it brings the game installed here along, without a new download or extra disk space, adds what it needs, and this environment stays as it is."), existing.name, fitName)
            : String(format: L10n.translate("'%@' is already on the %@ engine. Using it installs the game there, with what it needs, and this environment stays as it is."), existing.name, fitName))
            + memoryNote(recipe: recipe, memoryMB: memoryMB)
    }

    private static func engineAskOtherArch(recipe: Recipe, manifest: EngineManifest, name: String, installed: Bool,
                                           carriesGame: Bool) -> String {
        let download = installed ? "" : String(format: L10n.translate(", after a download of about %@"), downloadSize(manifest))
        let text: String
        switch (carriesGame, manifest.isNativeARM64, isVerified(recipe, on: manifest, named: name)) {
        case (true, true, true):
            text = L10n.translate("%@ is verified on the %@ engine, which runs natively on Apple silicon. This environment's engine runs through Rosetta, so the environment cannot move to it. A new environment gets a Steam of its own%@, and the game installed here comes along without a new download or extra disk space. This environment stays as it is.")
        case (true, false, true):
            text = L10n.translate("%@ is verified on the %@ engine, which runs through Rosetta. This environment's engine runs natively on Apple silicon, so the environment cannot move to it. A new environment gets a Steam of its own%@, and the game installed here comes along without a new download or extra disk space. This environment stays as it is.")
        case (true, true, false):
            text = L10n.translate("%@ is set up for the %@ engine, which runs natively on Apple silicon. This environment's engine runs through Rosetta, so the environment cannot move to it. A new environment gets a Steam of its own%@, and the game installed here comes along without a new download or extra disk space. This environment stays as it is.")
        case (true, false, false):
            text = L10n.translate("%@ is set up for the %@ engine, which runs through Rosetta. This environment's engine runs natively on Apple silicon, so the environment cannot move to it. A new environment gets a Steam of its own%@, and the game installed here comes along without a new download or extra disk space. This environment stays as it is.")
        case (false, true, true):
            text = L10n.translate("%@ is verified on the %@ engine, which runs natively on Apple silicon. This environment's engine runs through Rosetta, so the environment cannot move to it. A new environment starts empty%@, and the game has to be installed again.")
        case (false, false, true):
            text = L10n.translate("%@ is verified on the %@ engine, which runs through Rosetta. This environment's engine runs natively on Apple silicon, so the environment cannot move to it. A new environment starts empty%@, and the game has to be installed again.")
        case (false, true, false):
            text = L10n.translate("%@ is set up for the %@ engine, which runs natively on Apple silicon. This environment's engine runs through Rosetta, so the environment cannot move to it. A new environment starts empty%@, and the game has to be installed again.")
        case (false, false, false):
            text = L10n.translate("%@ is set up for the %@ engine, which runs through Rosetta. This environment's engine runs natively on Apple silicon, so the environment cannot move to it. A new environment starts empty%@, and the game has to be installed again.")
        }
        return String(format: text, recipe.title, name, download)
    }

    /// A recipe pinned to a preview engine this Mac does not see yet: Play asks before anything changes. Before
    /// 0.10.19 Play launched such a game on the current engine as if the recipe did not exist, which for Microsoft
    /// Flight Simulator 2024 was a Rosetta engine it cannot start on.
    public static func previewAsk(recipe: Recipe, manifest: EngineManifest, memoryMB: Int = Machine.memoryMB) -> String {
        let text: String
        switch (manifest.isNativeARM64, isVerified(recipe, on: manifest, named: shortEngineName(manifest))) {
        case (true, true):
            text = L10n.translate("%@ is verified on the %@ engine, which runs natively on Apple silicon and is still in preview: the game plays, with the rough edges its page lists. Highball offers that engine for this game, sets it up in an environment of its own, and leaves this one as it is.")
        case (false, true):
            text = L10n.translate("%@ is verified on the %@ engine, which is still in preview: the game plays, with the rough edges its page lists. Highball offers that engine for this game, sets it up in an environment of its own, and leaves this one as it is.")
        case (true, false):
            text = L10n.translate("%@ is set up for the %@ engine, which runs natively on Apple silicon and is still in preview. Its page lists the rough edges known so far. Highball offers that engine for this game, sets it up in an environment of its own, and leaves this one as it is.")
        case (false, false):
            text = L10n.translate("%@ is set up for the %@ engine, which is still in preview. Its page lists the rough edges known so far. Highball offers that engine for this game, sets it up in an environment of its own, and leaves this one as it is.")
        }
        let route = recipe.previewRouteNote.flatMap { $0.isEmpty ? nil : " " + $0 } ?? ""
        return String(format: text, recipe.title, shortEngineName(manifest)) + route + memoryNote(recipe: recipe, memoryMB: memoryMB)
    }

    /// "r5" for arm64-wine11.18-r5, the id itself when it carries no revision.
    public static func revisionName(_ m: EngineManifest) -> String {
        EngineManifest.revision(of: m.id).map { "r\($0)" } ?? m.id
    }

    /// An environment on an earlier revision of the preview line its game's recipe pins (AppState.pendingPreviewMove).
    public static func previewMoveAsk(recipe: Recipe, current: EngineManifest, manifest: EngineManifest, installed: Bool) -> String {
        let download = installed ? "" : String(format: L10n.translate(", after a download of about %@"), downloadSize(manifest))
        // The revision named is the one offered, so a run counts only on that very revision.
        let text = isVerified(recipe, on: manifest, named: revisionName(manifest))
            ? L10n.translate("%@ is now verified on %@ of its preview engine, and this environment still runs %@. Moving the environment switches it there%@ and keeps the game and everything else installed. The Windows setup re-runs, which takes a minute or two. Highball asks this once, and the environment's Engine setting can move it later.")
            : L10n.translate("%@ is now set up for %@ of its preview engine, and this environment still runs %@. Moving the environment switches it there%@ and keeps the game and everything else installed. The Windows setup re-runs, which takes a minute or two. Highball asks this once, and the environment's Engine setting can move it later.")
        return String(format: text, recipe.title, revisionName(manifest), revisionName(current), download)
    }

    /// A game whose recipe's engine needs a newer macOS than this Mac runs (AppState.pendingMacOS). `current` is
    /// "major.minor.patch", shown without a patch of 0.
    public static func macOSAsk(recipe: Recipe, floor: String, current: String) -> String {
        let shown = current.hasSuffix(".0") ? String(current.dropLast(2)) : current
        return String(format: L10n.translate("%@'s fix runs on an engine that needs macOS %@ or later, and this Mac runs macOS %@. Once macOS is updated, Play sets it up. You can also play without the fix, as before."),
                      recipe.title, floor, shown)
    }

    /// One sentence when the recipe names a memory floor this Mac is under, empty otherwise. The floor is the memory
    /// the game was tested with, so the sentence says that rather than a hard requirement: smaller Macs are untested,
    /// not ruled out (2026-10-19).
    public static func memoryNote(recipe: Recipe, memoryMB: Int) -> String {
        guard let short = recipe.memoryShortfall(memoryMB: memoryMB) else { return "" }
        return " " + String(format: L10n.translate("It was tested on Macs with %d GB of memory and this Mac has %d GB, so it may not run well here."),
                            short.needGB, short.haveGB)
    }

    /// `carriesGame`: a new environment gets the game installed here as a clone (AppState.createEnvironment), whatever
    /// the architecture. Only the other-architecture copy said so. This one said the game had to be installed again,
    /// which steered a player away from the new environment and toward moving this one, with every other program in
    /// it (the review of 0.10.33).
    private static func engineAskBody(recipe: Recipe, manifest: EngineManifest, name: String, installed: Bool, others: Int,
                                      carriesGame: Bool) -> String {
        let download = installed ? "" : String(format: L10n.translate(", after a download of about %@"), downloadSize(manifest))
        let verified = isVerified(recipe, on: manifest, named: name)
        if others == 0 {
            let text: String
            switch (verified, carriesGame) {
            case (true, false):
                text = L10n.translate("%@ is verified on the %@ engine, and this environment is not on it. Moving this environment switches it there%@ and keeps everything installed; the Windows setup re-runs when needed, a minute or two. A new environment starts empty, so the game has to be installed again.")
            case (false, false):
                text = L10n.translate("%@ is set up for the %@ engine, and this environment is not on it. Moving this environment switches it there%@ and keeps everything installed. The Windows setup re-runs when needed, which takes a minute or two. A new environment starts empty, so the game has to be installed again.")
            case (true, true):
                text = L10n.translate("%@ is verified on the %@ engine, and this environment is not on it. Moving this environment switches it there%@ and keeps everything installed. The Windows setup re-runs when needed, which takes a minute or two. A new environment gets a Steam of its own, and the game installed here comes along without a new download or extra disk space.")
            case (false, true):
                text = L10n.translate("%@ is set up for the %@ engine, and this environment is not on it. Moving this environment switches it there%@ and keeps everything installed. The Windows setup re-runs when needed, which takes a minute or two. A new environment gets a Steam of its own, and the game installed here comes along without a new download or extra disk space.")
            }
            return String(format: text, recipe.title, name, download)
        }
        let programs = others == 1 ? L10n.translate("the other program installed here") : String(format: L10n.translate("the %d other programs installed here"), others)
        let text: String
        switch (verified, carriesGame) {
        case (true, false):
            text = L10n.translate("%@ is verified on the %@ engine, and this environment is not on it. A new environment keeps %@ where they are and starts empty, so the game has to be installed again. Moving this environment switches it there%@ and keeps everything installed, but %@ then run on that engine too, which suits some games and not others; the Windows setup re-runs when needed, a minute or two.")
        case (false, false):
            // Worded for one program as for several, since the same phrase fills both places.
            text = L10n.translate("%@ is set up for the %@ engine, and this environment is not on it. A new environment leaves %@ untouched and starts empty, so the game has to be installed again. Moving this environment switches it there%@ and keeps everything installed, but %@ would then run on that engine too, which suits some games and not others. The Windows setup re-runs when needed, which takes a minute or two.")
        case (true, true):
            text = L10n.translate("%@ is verified on the %@ engine, and this environment is not on it. A new environment leaves %@ untouched, and the game installed here comes along without a new download or extra disk space. Moving this environment switches it there%@ and keeps everything installed, but %@ would then run on that engine too, which suits some games and not others. The Windows setup re-runs when needed, which takes a minute or two.")
        case (false, true):
            text = L10n.translate("%@ is set up for the %@ engine, and this environment is not on it. A new environment leaves %@ untouched, and the game installed here comes along without a new download or extra disk space. Moving this environment switches it there%@ and keeps everything installed, but %@ would then run on that engine too, which suits some games and not others. The Windows setup re-runs when needed, which takes a minute or two.")
        }
        return String(format: text, recipe.title, name, programs, download, programs)
    }
}
