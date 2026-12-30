import AppKit
import Foundation
import HighballKit
import Observation
import os

/// The Settings tabs, so a deep link can select one.
enum SettingsTab: Hashable { case general, environments, engine, troubleshooting }

/// A cloud-save conflict: this Mac's saves and the cloud's both changed since the last sync, so
/// nothing moved and the player picks which copy wins (GOGSaves, EpicSaves).
struct GOGSaveConflict: Identifiable {
    enum Choice { case useCloud, keepMac, skip }
    let id = UUID()
    let title: String
    /// Asked before Play (the launch waits) or after the game ended.
    let beforePlay: Bool
    /// An Epic game's (EpicSaves), and whether it is the first sync of saves on both sides.
    var epic = false
    var firstSync = false
    let resolve: (Choice) -> Void
}

@Observable @MainActor
final class AppState {
    var engines: [InstalledEngine] = []
    /// frame generation shim directory per engine id, resolved once in refresh() so the settings view does not repair links on every redraw
    var lsfgShimDirs: [String: URL] = [:]
    var bottles: [Bottle] = []
    /// Directories under bottles/ that aren't loadable bottles. Shown alongside the real
    /// ones so a bottle whose settings file is gone still has somewhere to be acted on (#38).
    var damagedBottles: [DamagedBottle] = []
    /// Bottles with a delete in flight. Their rows show it and refuse a second click.
    var deletingBottles: Set<String> = []
    var selectedBottle: String?
    /// Which Settings tab to show. A deep link (the library's "Open Troubleshooting") sets it
    /// before opening the window; the TabView binds its selection to it.
    var settingsTab: SettingsTab = .general
    var gamesByBottle: [String: [SteamGame]] = [:]
    /// The library can look empty while its first store scans are still running. Keep the
    /// connect/install empty state out of view until those scans have had a chance to populate it.
    private(set) var steamOwnedLibraryLoaded = false
    private(set) var epicLibraryLoaded = false
    private(set) var gogLibraryLoaded = false
    private(set) var gogMacLibraryLoaded = false
    var libraryLoading: Bool {
        !steamOwnedLibraryLoaded || !epicLibraryLoaded || !gogLibraryLoaded || !gogMacLibraryLoaded || epicLoading || gogLoading
    }
    /// What Battle.net installed in each bottle, from its own records (BattleNetLibrary, highball#417).
    var battleNetByBottle: [String: [BattleNetGame]] = [:]
    /// The Steam account's games per bottle, installed or not (SteamOwnedLibrary, highball#199).
    var steamOwnedByBottle: [String: [OwnedSteamGame]] = [:]
    /// What Steam's app data says about each owned game's Mac build (MacAppInfoBuild), by appid.
    /// Built with steamOwnedByBottle, so the library's tiles look it up instead of searching.
    var macAppInfoByAppID: [Int: MacAppInfoBuild] = [:]
    var gameDB = GameDB(directories: [])

    // Long-running work
    var busy = false
    var busyTitle = ""
    var stage = ""
    var logLines: [String] = []
    var showLog = false
    // Onboarding legibility (#31): a first-time user should never have to guess whether
    // something is working, finished, or stuck.
    var stageHint = ""                  // recipe-declared "slow step, this is normal" text
    var busyStartedAt: Date?            // drives the "running for N min" row
    var busyExpected: String?           // human duration ("usually 20–40 minutes")
    var lastOutputAt: Date?             // liveness: when the task last produced output
    var doneState: DoneState?           // explicit success panel with an optional next step
    struct DoneState {
        var title: String
        var ctaTitle: String?
        var cta: (() -> Void)?
        /// No done row: a session or the Steam row took over from the busy operation.
        var silent = false
        static let handedOff = DoneState(title: "", ctaTitle: nil, cta: nil, silent: true)
    }
    // The activity strip (UX plan 0.5): what the busy operation can show beyond its title.
    struct Transfer: Equatable { var received: Int64; var total: Int64? }
    var busyProgress: Transfer?         // bytes of the current download, for the bar
    var transferRate: Double?           // measured bytes per second, never a prediction
    /// How a busy operation can be stopped, and what stopping does. A download stops cleanly
    /// (the partial file stays); a launch stops by ending the bottle's processes.
    enum BusyStop {
        case cancelTask(label: String)
        case killBottle(Bottle, label: String)
        /// A Windows step (installer, recipe) cannot stop cleanly: the bottle is ended and the
        /// repair path runs right after, and the button says so (UX plan §3.3).
        case killBottleThenRepair(Bottle, label: String)
        var label: String {
            switch self {
            case .cancelTask(let l), .killBottle(_, let l), .killBottleThenRepair(_, let l): return l
            }
        }
        var stoppedTitle: String {
            switch self {
            case .cancelTask: return L("Stopped. Nothing already downloaded is lost.")
            case .killBottle: return L("Stopped.")
            case .killBottleThenRepair: return L("Stopped. Repairing the environment so nothing half-installed stays behind.")
            }
        }
        var bottleToRepair: Bottle? {
            if case .killBottleThenRepair(let b, _) = self { return b }
            return nil
        }
    }
    var busyStop: BusyStop?
    @ObservationIgnored private var busyTask: Task<Void, Never>?
    @ObservationIgnored private var transferSamples: [ActivityText.Sample] = []
    @ObservationIgnored private var stopRequested = false

    // Onboarding
    var rosettaInstalled = true
    /// Rosetta stopped working on a Mac that already has an engine that needs it: the app asks to install it.
    var rosettaMissing = false
    /// Get started will install Rosetta first: the Mac lacks it and the bundled engine needs it.
    var setupInstallsRosetta = false
    /// Whether the engine Get started installs is Intel code. Every engine shipped so far is; the
    /// arm64 line (private/notes/rosetta-transition-plan.md) says `requires: []` and skips Rosetta.
    static var bundledEngineRequiresRosetta: Bool {
        guard let url = bundledManifest, let m = try? EngineManifest.load(from: url) else { return true }
        return m.requiresRosetta
    }

    /// Installs Rosetta for an existing install, from the ask that rosettaMissing raises.
    func installRosettaNow() {
        rosettaMissing = false
        runBusy(L("Installing Rosetta, Apple's compatibility layer"), expected: L("a minute or two")) { [self] in
            try await Self.installRosetta()
            await MainActor.run { self.rosettaInstalled = true; self.appendLog("Rosetta installed"); self.refresh() }
        }
    }
    var needsOnboarding = false
    var showGPTKLicense = false
    var gptkLicenseText = ""

    // Crash follow-up
    var crashSuggestion: CrashSuggestion?
    struct CrashSuggestion {
        let program: String
        /// The bottle that was actually launched. The alert used to edit `selectedBottle`, which
        /// `launchGame` never sets — so accepting could rewrite an unrelated bottle, or none.
        let bottleName: String
        /// The renderer to offer next.
        let renderer: Renderer
        let logPath: String
        /// The renderer the program actually ran under, and how long it lived: the facts the
        /// alert can state as detected.
        var current: Renderer
        var seconds: Int
        /// Another installed engine to offer as the second way out, when there is one.
        var alternateEngine: InstalledEngine? = nil
        /// The library item this launch belongs to, when it is a game: accepting then changes the
        /// mode for that game alone, never the whole environment.
        var itemID: String? = nil
    }

    /// A game that ran, badly by the player's account, with another mode to try next time (the
    /// guided renderer trial, ux-plan item 1). One click sets it for this game only.
    struct RendererTrial {
        let itemID: String
        let title: String
        let current: Renderer
        let next: Renderer
    }
    var rendererTrial: RendererTrial?

    /// Graphics modes chosen per game (library id), the store's copy for the views.
    var libraryOverrides: [String: Renderer] = [:]
    func rendererOverride(for item: LibraryItem) -> Renderer? { libraryOverrides[item.id] }
    /// Launch arguments the player set for a game (highball#236), by library id.
    var libraryLaunchArgs: [String: [String]] = [:]
    func launchArguments(for item: LibraryItem) -> [String] { libraryLaunchArgs[item.id] ?? [] }
    func setLaunchArguments(_ line: String, for item: LibraryItem) {
        let args = ArgumentLine.split(line)
        guard args != launchArguments(for: item) else { return }
        libraryStore.setLaunchArguments(args, for: item.id)
        libraryLaunchArgs = libraryStore.launchArguments()
        appendLog(args.isEmpty ? "\(item.id): launch arguments cleared" : "\(item.id): launch arguments set to \(ArgumentLine.join(args))")
    }
    /// The display (CoreGraphics UUID) a game's window moves to, by library id.
    var libraryDisplays: [String: String] = [:]
    func displayChoice(for item: LibraryItem) -> String? { libraryDisplays[item.id] }
    func setDisplay(_ uuid: String?, for item: LibraryItem) {
        guard uuid != displayChoice(for: item) else { return }
        if uuid != nil { _ = WindowMover.ensureTrusted(prompt: true) }
        libraryStore.setDisplay(uuid, for: item.id)
        libraryDisplays = libraryStore.displayChoices()
        let name = uuid.flatMap { u in Monitor.connected().first { $0.id == u }?.name }
        appendLog(uuid == nil ? "\(item.id): display back to the main one" : "\(item.id): display set to \(name ?? "a disconnected display")")
    }
    func setRendererOverride(_ renderer: Renderer?, for id: String) {
        libraryStore.setRendererOverride(renderer, for: id)
        libraryOverrides = libraryStore.rendererOverrides()
        appendLog(renderer.map { "\(id): graphics mode set to \($0.rawValue) for this game" } ?? "\(id): per-game graphics mode choice cleared")
    }

    /// A game whose last run asked Windows for a fullscreen size this Mac never switched to.
    /// One click tells Wine to pretend the switch happened and scale the game to the screen.
    struct ModesetTrial {
        let itemID: String
        let title: String
    }
    var modesetTrial: ModesetTrial?
    func acceptModesetTrial() {
        defer { modesetTrial = nil }
        guard let trial = modesetTrial, let item = libraryItems.first(where: { $0.id == trial.itemID }) else { return }
        setDisplayModeEmulation(true, for: item)
    }

    /// "Had problems" on the post-play row: offer the next mode for this game, then the report.
    func offerRendererTrial(for record: SessionRecord) {
        postPlay = nil
        guard let bottle = bottles.first(where: { $0.name == record.bottle }), let engine = engine(for: bottle),
              let item = libraryItems.first(where: { $0.steamAppID != nil && $0.steamAppID == record.appid })
                ?? libraryItems.first(where: { $0.title == record.title && $0.bottleName == record.bottle }) else { return }
        // A game that came up in a corner of the screen, with the mouse landing away from what it
        // draws, is not asking for another graphics mode: it asked for a fullscreen size the Mac
        // did not switch to, and every mode behaves the same (highball#67, #103). The log says
        // which of the two happened, so offer the fix that matches rather than a mode to try. A box
        // partly on counts too: the log shows the program that asked did not have the value, as
        // the old switch left Bannerlord, its Digital Companion alone (highball#963).
        if let emulated = displayModeEmulation(for: item), emulated != .on, let log = lastLaunchLog(for: item),
           DisplayModeEmulation.looksUnswitched(log: log) {
            modesetTrial = ModesetTrial(itemID: item.id, title: item.title)
            return
        }
        let current = record.renderer.flatMap(Renderer.init(rawValue:))
            ?? bottle.settings.launchRenderer(for: gameDB.entry(for: item), gameOverride: rendererOverride(for: item))
            ?? bottle.settings.renderer
        let next = Renderer.suggestion(after: current, d3dmetalAvailable: engine.rendererDir("d3dmetal") != nil,
                                       vkd3dAvailable: engine.rendererDir("vkd3d") != nil)
        rendererTrial = RendererTrial(itemID: item.id, title: item.title, current: current, next: next)
    }
    func acceptRendererTrial() {
        guard let trial = rendererTrial else { return }
        setRendererOverride(trial.next, for: trial.itemID)
        rendererTrial = nil
    }

    /// A component-only engine update (same Wine) applies itself, once per launch, when nothing
    /// runs in any environment: the move kills a bottle's Wine processes, so a running game or
    /// Steam client makes it wait for the next launch (EngineStore.autoUpdateAllowed).
    private var autoUpdateTried = false
    func maybeAutoUpdateEngine() {
        #if DEBUG
        // HB_DEBUG_NO_ENGINE_UPDATE=1 keeps a scratch build from downloading and applying an engine
        // update in the home it is pointed at: one launched for screenshots on the test Mac pulled
        // a whole engine into its real home (2026-10-06).
        if ProcessInfo.processInfo.environment["HB_DEBUG_NO_ENGINE_UPDATE"] != nil { return }
        #endif
        guard !autoUpdateTried, !busy, !needsOnboarding, runningSessions.isEmpty,
              let update = engineUpdate, let current = defaultEngine,
              EngineStore.autoUpdateAllowed(from: current.manifest, to: update) else { return }
        autoUpdateTried = true
        let prefixes = bottles.map(\.url)
        Task { [weak self] in
            let steamUp = await Task.detached { !WineRunner.runningSteamPrefixes(in: prefixes).isEmpty }.value
            await MainActor.run {
                guard let self else { return }
                if steamUp { self.appendLog("engine \(update.id) is ready; it applies itself once Steam is closed"); self.autoUpdateTried = false; return }
                self.appendLog("engine \(update.id) is the same Wine as \(current.id): applying it now, no click needed")
                self.updateEngine()
            }
        }
    }

    /// The engine the crash alert offers next to the renderer suggestion, if another one is installed.
    func alternateEngine(for bottle: Bottle) -> InstalledEngine? {
        EngineStore.alternateEngine(for: bottle.settings.engineID, installed: engines, defaultID: defaultEngine?.id)
    }

    var errorMessage: String?
    /// The recovery the error alert shows (headline, meaning, one button) and what its button
    /// runs. Set together with errorMessage, which keeps the raw text for the details view.
    var errorRecovery: Recovery?
    var errorRetry: (() -> Void)?
    var errorBottle: Bottle?
    var showErrorDetails = false

    /// The one place failures are put in front of the user: the recovery sentences on the alert,
    /// the raw description behind Details, and the retry the button runs when the recovery
    /// says so. `bottle` lets a Repair recovery know what to repair.
    func fail(_ error: Error, retry: (() -> Void)? = nil, bottle: Bottle? = nil) {
        errorIsPartialSuccess = false
        errorRecovery = Recovery.describe(error)
        errorRetry = retry
        errorBottle = bottle
        errorMessage = Self.message(for: error)
        errorDetailsText = errorMessage ?? ""
    }
    /// The raw description of the last failure, for the Details sheet.
    var errorDetailsText = ""
    /// True when errorMessage describes an operation that SUCCEEDED with something left over,
    /// so the alert can say so instead of calling it a failure.
    var errorIsPartialSuccess = false

    // MARK: One Library (Phase 2)

    /// Which primary surface the detail column shows. `selectedBottle` keeps backing every
    /// bottle action and the File-menu commands; it just stopped being the router.
    var libraryItems: [LibraryItem] = []
    var libraryPlays: [String: LibraryStore.PlayRecord] = [:]
    var libraryStore: LibraryStore { LibraryStore(paths: paths) }

    func rebuildLibrary() {
        steamInstallers = gamesByBottle.mapValues { games in
            Dictionary(games.compactMap { game in game.lastOwner.map { (game.appid, $0) } }, uniquingKeysWith: { a, _ in a })
        }
        customNames = nameStore.names()
        carryOverGOGCoveredPins()
        libraryItems = LibraryIndex.build(bottles: bottles, steamByBottle: gamesByBottle,
                                          steamOwnedByBottle: steamOwnedByBottle, macInstalled: includeMacSteam ? macSteamGames : [],
                                          epicOwned: epicOwned, epicInstalls: epicInstalls,
                                          gogGames: gogGames, gogInstalledByBottle: gogInstalledByBottle, gogLaunchChoice: gogSettings.launchChoice,
                                          gogMacInstalled: Set(gogMacInstalled.keys),
                                          epicMacInstalled: Set(epicMacInstalls.keys),
                                          battleNetByBottle: battleNetByBottle,
                                          plays: libraryPlays, defaultBottle: defaultBottle?.name,
                                          pinExists: { bottle, pin in
                                              // follows links, so a link to a file that is gone counts as missing
                                              FileManager.default.fileExists(atPath: pin.executableURL(driveC: bottle.driveC).path)
                                          })
        sortLibraryByDisplayTitle()
        if let deferred = deferredPlayLink { resolvePlayLink(deferred.request) }
        refreshMacFlags()
    }

    // MARK: Whose Steam games

    /// The accounts that have signed in to each environment's Steam, newest sign-in first.
    var steamAccountsByBottle: [String: [SteamAccount]] = [:] {
        didSet { steamAccountIDsByBottle = steamAccountsByBottle.mapValues { Set($0.map(\.id)) } }
    }
    @ObservationIgnored private var steamAccountIDsByBottle: [String: Set<UInt64>] = [:]
    /// Every account across them, once each, sorted by display name.
    private(set) var steamAccounts: [SteamAccount] = [] {
        didSet { steamAccountIDs = Set(steamAccounts.map(\.id)) }
    }
    @ObservationIgnored private var steamAccountIDs: Set<UInt64> = []
    /// Games that appeared while only one account had signed in to their Steam: that account's
    /// (SteamAccounts.earlyArrivals).
    var steamEarlyArrivals: [Int: UInt64] = [:] {
        didSet { mergeSteamArrivals() }
    }
    /// Which account each game is put down to arriving with: what Highball saw arrive, else what
    /// the first sign-ins imply. Merged when either changes, not for every tile the account
    /// filter looks at.
    private var steamAddedBy: [Int: UInt64] = [:]
    /// Who installed each Steam game, per environment, from the install records' LastOwner:
    /// built with the library, so the account filter looks it up rather than scanning.
    @ObservationIgnored private var steamInstallers: [String: [Int: UInt64]] = [:]
    /// Kept on disk (steam-accounts.json): which account was signed in when a game first
    /// appeared, the owners the player chose, and the games already seen in each environment.
    private var steamBook = SteamBook() {
        didSet { mergeSteamArrivals() }   // rare: loaded, a game noted, a choice set
    }

    private func mergeSteamArrivals() {
        // What Highball saw arrive wins over what the first sign-ins imply.
        steamAddedBy = steamBook.added.merging(steamEarlyArrivals) { seen, _ in seen }
    }

    private struct SteamBook: Codable {
        var added: [Int: UInt64] = [:]
        var chosen: [Int: Set<UInt64>] = [:]
        /// Per environment, so one added later gets its own first look instead of its whole
        /// library being put down to whoever is signed in.
        var seen: [String: Set<Int>] = [:]

        init() {}

        // Each field optional on read: an earlier file kept `seen` for every environment at once,
        // and dropping it only means one more first look, which marks and puts down nothing.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            added = (try? c.decodeIfPresent([Int: UInt64].self, forKey: .added)) ?? [:]
            chosen = (try? c.decodeIfPresent([Int: Set<UInt64>].self, forKey: .chosen)) ?? [:]
            seen = (try? c.decodeIfPresent([String: Set<Int>].self, forKey: .seen)) ?? [:]
        }
    }

    private var steamBookFile: URL { paths.home.appending(path: "steam-accounts.json") }
    @ObservationIgnored private var steamBookLoaded = false

    private func loadSteamBook() {
        guard !steamBookLoaded else { return }
        steamBookLoaded = true
        steamBook = (try? JSONDecoder().decode(SteamBook.self, from: Data(contentsOf: steamBookFile))) ?? SteamBook()
    }

    private func saveSteamBook() {
        try? JSONEncoder().encode(steamBook).write(to: steamBookFile, options: .atomic)
    }

    /// Games appearing for the first time are put down to the account signed in to the Steam
    /// they appeared in (SteamAccounts.noteArrivals).
    private func noteNewSteamGames(_ appIDsByBottle: [String: Set<Int>], signedIn: [String: UInt64]) {
        loadSteamBook()
        var book = steamBook
        var changed = false
        for (bottle, appIDs) in appIDsByBottle.sorted(by: { $0.key < $1.key }) {
            var seen = book.seen[bottle] ?? []
            if SteamAccounts.noteArrivals(appIDs, signedIn: signedIn[bottle], firstLook: book.seen[bottle] == nil,
                                          seen: &seen, added: &book.added) || book.seen[bottle] == nil {
                book.seen[bottle] = seen
                changed = true
            }
        }
        guard changed else { return }
        steamBook = book
        saveSteamBook()
    }

    /// Whose a Steam game is, as far as this Mac can tell (SteamAccounts.owners), among the
    /// accounts of the Steams that hold it (steamAccounts(for:)), with every copy's installer;
    /// every one of those accounts when there is no sign (`.unknown`). nil with fewer than two
    /// accounts across this Mac, when no Steam holding it has an account yet, and for a game that
    /// is not Steam's. Runs for every tile while the library's account filter is on, so it unions
    /// the cached id sets instead of building account lists.
    func steamOwners(for item: LibraryItem) -> SteamAccounts.Owners? {
        guard item.source == .steam, steamAccountIDs.count > 1, let appID = item.steamAppID else { return nil }
        let homes = steamHomes(for: item)
        let present = homes.reduce(into: Set<UInt64>()) { $0.formUnion(steamAccountIDsByBottle[$1] ?? []) }
        guard !present.isEmpty else { return nil }
        let installers = Set(homes.compactMap { steamInstallers[$0]?[appID] })
        return SteamAccounts.owners(appID: appID, installedBy: installers, added: steamAddedBy,
                                    chosen: steamBook.chosen, present: present)
    }

    /// The environments holding a Steam game: the tile's own first, then its other copies'.
    func steamHomes(for item: LibraryItem) -> [String] {
        ([item.bottleName].compactMap { $0 } + item.otherBottles).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// The accounts of the Steams that hold a game (SteamAccounts.accounts(in:byBottle:)): what
    /// the Account row offers and whose games the library's account filter looks among.
    func steamAccounts(for item: LibraryItem) -> [SteamAccount] {
        SteamAccounts.accounts(in: steamHomes(for: item), byBottle: steamAccountsByBottle)
    }

    /// Who installed a Steam game, for its page (SteamAccounts.installer(among:known:)): the
    /// install records of the copies in steamHomes order, the tile's own first, then any other
    /// environment's by name, so the page names the same account at every launch.
    func steamInstaller(for item: LibraryItem) -> UInt64? {
        guard let appID = item.steamAppID else { return nil }
        let homes = steamHomes(for: item)
        let others = steamInstallers.keys.filter { !homes.contains($0) }.sorted()
        let known = homes.reduce(into: Set<UInt64>()) { $0.formUnion(steamAccountIDsByBottle[$1] ?? []) }
        return SteamAccounts.installer(among: (homes + others).compactMap { steamInstallers[$0]?[appID] }, known: known)
    }

    /// The player's own answer to whose a game is; nil goes back to Highball's guess.
    func setSteamOwners(_ accounts: Set<UInt64>?, for item: LibraryItem) {
        guard let appID = item.steamAppID else { return }
        loadSteamBook()
        steamBook.chosen[appID] = accounts
        saveSteamBook()
    }

    func steamAccountName(_ id: UInt64) -> String? { steamAccounts.first { $0.id == id }?.displayName }

    // MARK: Games kept out of the library (highball#445)

    /// Library ids the player hid (LibraryStore). The library leaves them out unless its Hidden
    /// filter is on; nothing else about the game changes.
    var hiddenItems: Set<String> = []
    func isHidden(_ item: LibraryItem) -> Bool { LibraryStore.isHidden(item.id, in: hiddenItems) }
    func setHidden(_ hidden: Bool, for item: LibraryItem) {
        guard hidden != isHidden(item) else { return }
        libraryStore.setHidden(hidden, for: item.id)
        hiddenItems = libraryStore.hiddenIDs()
        appendLog("\(item.id): \(hidden ? "hidden from the library" : "back in the library")")
    }

    /// Whether the games Steam for Mac installed are listed. Off, Highball leaves Steam for Mac out:
    /// its installs get no tile and count as not installed, so Play uses the Windows version.
    var includeMacSteam = true
    func setIncludeMacSteam(_ on: Bool) {
        guard on != includeMacSteam else { return }
        libraryStore.setIncludesMacSteam(on)
        includeMacSteam = on
        rebuildLibrary()
        appendLog(on ? "games from Steam for Mac are listed in the library" : "games from Steam for Mac are left out of the library")
    }

    // MARK: Names people give their games

    /// Custom names by item id (NameStore). A renamed game sorts, searches and shows under its
    /// new name; the store's own title stays the key for the database and for Steam.
    var customNames: [String: String] = [:]
    var nameStore: NameStore { NameStore(paths: paths) }
    /// The tile whose rename field is open, and the text in it.
    var renaming: LibraryItem?
    var renameText = ""

    func displayTitle(_ item: LibraryItem) -> String { NameStore.name(for: item.id, in: customNames) ?? item.title }

    func beginRename(_ item: LibraryItem) {
        renameText = displayTitle(item)
        renaming = item
    }

    /// Saves the name in the field; a blank resets to the store's title.
    func rename(_ item: LibraryItem, to name: String) {
        do {
            try nameStore.setName(name, for: item.id)
            customNames = nameStore.names()
            sortLibraryByDisplayTitle()
        } catch { fail(error) }
        renaming = nil
    }

    func resetName(for item: LibraryItem) { rename(item, to: "") }

    private func sortLibraryByDisplayTitle() {
        guard !customNames.isEmpty else { return }
        libraryItems.sort { displayTitle($0).localizedCaseInsensitiveCompare(displayTitle($1)) == .orderedAscending }
    }

    // MARK: Mac builds on Steam

    /// What Steam for Mac has installed (MacSteam), refreshed with the bottles' own installs.
    var macSteamGames: [SteamGame] = []

    /// Steam for Mac, when it is one of the apps registered for steam:// (MacSteam.app).
    var steamForMacApp: URL? {
        MacSteam.app(among: NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "steam://run/0")!))
    }

    var steamForMacInstalled: Bool { steamForMacApp != nil }

    /// Opens a steam:// URL with Steam for Mac itself, never the scheme's default handler.
    private func openInSteamForMac(_ url: URL) -> Bool {
        guard let app = steamForMacApp else { return false }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    /// Starts the native build through Steam for Mac.
    func playOnMac(_ item: LibraryItem) {
        if item.source == .gog { gogPlayMac(item); return }
        if item.source == .epic { epicPlayMac(item); return }
        guard let appid = item.steamAppID else { return }
        recordPlay(item)
        if openInSteamForMac(URL(string: "steam://run/\(appid)")!),
           let game = macSteamGames.first(where: { $0.appid == appid }), !game.installdir.isEmpty {
            watchMacSteamGame(item.id, markers: SessionWatch.markers(installdir: game.installdir))
        }
    }

    /// Follows a game Steam for Mac started for Highball by its process, whose path runs through
    /// its steamapps/common folder: up to ten minutes for it to appear (Steam may update it first),
    /// then until it quits. `highball play --wait` reads it (writeRunningGames), and the strip
    /// shows it starting, then running (macRuns).
    private func watchMacSteamGame(_ id: String, markers: [String]) {
        macSteamStarting.insert(id)
        Task { [weak self] in
            defer { self?.macSteamStarting.remove(id) }
            var seen = false
            for _ in 0..<300 {
                try? await Task.sleep(for: .seconds(2))
                let alive = SessionWatch.isAlive(markers: markers, ps: await Self.processList())
                guard let self else { return }
                if alive, !seen {
                    seen = true; self.macLaunchedAt[id] = Date()
                    self.macSteamStarting.remove(id); self.macSteamRunning.insert(id)
                }
                if seen, !alive { self.macSteamRunning.remove(id); return }
            }
            while seen {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                if !SessionWatch.isAlive(markers: markers, ps: await Self.processList()) { self.macSteamRunning.remove(id); return }
            }
        }
    }

    /// Hands the game to Steam for Mac, whose own dialog asks where to put it; without it, the
    /// download page for Steam for Mac.
    func installOnMac(_ item: LibraryItem) {
        if item.source == .gog { gogInstallMac(item); return }
        if item.source == .epic { epicInstallMac(item); return }
        guard let appid = item.steamAppID else { return }
        if !openInSteamForMac(URL(string: "steam://install/\(appid)")!) {
            NSWorkspace.shared.open(URL(string: "https://store.steampowered.com/about/")!)
        }
    }

    /// Store `platforms.mac` per appid (MacFlagStore), for Steam games whose appinfo lists macOS.
    var macFlags: [Int: Bool] = [:]
    /// Asked this session, answered or not: a store outage must not turn every library rebuild
    /// into another round of requests.
    private var macFlagsAsked: Set<Int> = []
    private var macFlagsTask: Task<Void, Never>?

    func refreshMacFlags() {
        var listsMac: [Int: Bool] = [:]
        for game in steamOwnedByBottle.values.joined() { listsMac[game.appid] = game.listsMac }
        let appids = MacFlagStore.worthAsking(libraryItems.compactMap { $0.source == .steam ? $0.steamAppID : nil },
                                              listsMac: listsMac)
        let ask = appids.filter { macFlags[$0] == nil && !macFlagsAsked.contains($0) }
        guard !ask.isEmpty, macFlagsTask == nil else { return }
        macFlagsAsked.formUnion(ask)
        let store = MacFlagStore(paths: paths)
        macFlagsTask = Task { [weak self] in
            let flags = await store.refresh(ask)
            self?.macFlags.merge(flags) { $1 }
            self?.macFlagsTask = nil
            self?.refreshMacFlags()   // games that joined the library meanwhile (the owned list loads after installs)
        }
    }

    /// Play on Mac leads for this item (see MacSteamBuild.leads).
    func prefersMacBuild(_ item: LibraryItem) -> Bool {
        if item.source == .gog || item.source == .epic {
            let arch = item.source == .gog ? item.gogID.flatMap { gogMacInstalled[$0] }?.arch : item.epicAppName.flatMap { epicMacArch[$0] }
            return StoreMacBuild.leads(entry: gameDB.entry(for: item), installedOnMac: item.installedOnMac, arch: arch)
        }
        return MacSteamBuild.leads(entry: gameDB.entry(for: item), installedOnMac: item.installedOnMac,
                            appInfo: item.steamAppID.flatMap { macAppInfoByAppID[$0] })
    }

    func macSteamBuild(for item: LibraryItem) -> MacSteamBuild? {
        guard item.source == .steam else { return nil }
        return MacSteamBuild.resolve(entry: gameDB.entry(for: item), storeMac: item.steamAppID.flatMap { macFlags[$0] },
                                     installedOnMac: item.installedOnMac,
                                     appInfo: item.steamAppID.flatMap { macAppInfoByAppID[$0] })
    }

    /// The verified fix recipe for a library item, if the db has one (db entry id == recipe id).
    func fixRecipe(for item: LibraryItem) -> HighballKit.Recipe? {
        guard let entry = gameDB.entry(for: item),
              let recipe = Self.recipe(entry.id).map({ routed($0, for: item) }), recipe.kind == .game else { return nil }
        // A recipe pinned to an engine this install does not see (a line still in preview) is not
        // offered: the game page and Play stay as they were before the recipe existed.
        let defaults = UserDefaults.standard
        if EngineChannels.hidesPin(recipe.engine, bundled: Self.bundledManifests,
                                   beta: defaults.bool(forKey: UpdateChannels.betaDefaultsKey),
                                   preview: defaults.bool(forKey: EngineChannels.previewDefaultsKey),
                                   optedIn: Self.previewOptIns) { return nil }
        return recipe
    }

    /// The game's own recipe from the database, whatever the channel of the engine it names (fixRecipe hides a recipe
    /// pinned to a hidden engine), for what Play checks before anything else. An opt-in recipe stays the page's
    /// business, as everywhere.
    func gameRecipe(for item: LibraryItem) -> HighballKit.Recipe? {
        guard let entry = gameDB.entry(for: item), let recipe = Self.recipe(entry.id).map({ routed($0, for: item) }),
              recipe.kind == .game, !recipe.isOptIn
        else { return nil }
        return recipe
    }

    /// The recipe the environment `item` plays in goes by (Recipe.routed).
    private func routed(_ recipe: HighballKit.Recipe, for item: LibraryItem) -> HighballKit.Recipe {
        recipe.routed(onEngine: bottles.first { $0.name == item.bottleName }?.settings.engineID)
    }

    /// The preview route a game's recipe offers (Recipe.previewRoute) where this Mac can run it and the game does not
    /// play on it already, with the newest revision of its line.
    func routeOffer(for item: LibraryItem) -> (recipe: HighballKit.Recipe, manifest: EngineManifest)? {
        guard let entry = gameDB.entry(for: item), let base = Self.recipe(entry.id), base.kind == .game, !base.isOptIn,
              let route = base.route, let pin = route.engine,
              !routed(base, for: item).isPreviewRoute else { return nil }
        let revisions = Self.bundledManifests.filter { EngineManifest.line(of: $0.id) == EngineManifest.line(of: pin) && $0.runs(onMacOS: EngineManifest.currentMacOS) }
        guard let manifest = revisions.max(by: { (EngineManifest.revision(of: $0.id) ?? 0) < (EngineManifest.revision(of: $1.id) ?? 0) }) else { return nil }
        return (route, manifest)
    }

    /// Games Play has asked about their preview route: the ask comes once, the game page can ask again.
    static let previewRouteAskedKey = "previewRouteAsked"
    static func firstPreviewRouteAsk(game: String) -> Bool {
        var asked = UserDefaults.standard.stringArray(forKey: previewRouteAskedKey) ?? []
        guard !asked.contains(game) else { return false }
        asked.append(game)
        UserDefaults.standard.set(asked, forKey: previewRouteAskedKey)
        return true
    }

    /// The preview engine a game's recipe pins while this Mac does not see it (EngineChannels.previewToOffer): Play
    /// asks the player before anything changes. An opt-in recipe stays the page's business, as everywhere.
    func previewOffer(for item: LibraryItem) -> (recipe: HighballKit.Recipe, manifest: EngineManifest)? {
        guard let recipe = gameRecipe(for: item) else { return nil }
        let defaults = UserDefaults.standard
        guard let manifest = EngineChannels.previewToOffer(pin: recipe.engine, bundled: Self.bundledManifests,
                                                           beta: defaults.bool(forKey: UpdateChannels.betaDefaultsKey),
                                                           preview: defaults.bool(forKey: EngineChannels.previewDefaultsKey),
                                                           optedIn: Self.previewOptIns) else { return nil }
        return (recipe, manifest)
    }


    /// The "never pick a bottle first" guarantee: every Play in the library resolves the
    /// item's own bottle and dispatches by source. Play also means "make it work the way
    /// the db verified it": an unapplied fix recipe whose steps are all harmless (config
    /// files, renderer — no wine processes, no installs) is applied silently first; one
    /// with heavy steps asks, with the cost stated.
    /// `renderer` forces one graphics mode for this launch (the D3DMetal ask's "play with the
    /// other mode"); nil lets the row and the environment decide.
    /// `windowsBuild` plays the bottle's copy of a game Steam for Mac also has installed; without
    /// it the native build goes first.
    func play(_ item: LibraryItem, renderer: Renderer? = nil, windowsBuild: Bool = false) {
        if prefersMacBuild(item), renderer == nil, !windowsBuild { playOnMac(item); return }
        // One build at a time: the Mac build Highball started is still running, and both would
        // sign in to the same store client and upload the same saves.
        if macGameProcesses[item.id] != nil {
            fail(HighballError.failed(String(format: L("%@ is running as its Mac version. Quit it first."), item.title)))
            return
        }
        guard let bottleName = item.bottleName,
              let found = bottles.first(where: { $0.name == bottleName }) else { return }
        // A Dock shortcut can bypass the game page. Let the right Steam finish the update
        // before applying a fix, restarting its client or recording a play.
        if item.needsSteamUpdate { showSteam(in: found); return }
        var bottle = found
        // A recipe whose engine needs a newer macOS than this Mac runs, on every revision the app ships (the arm64 line
        // needs macOS 26.5, the D3DMetal 4 revisions macOS 27): say so before any question or download. Until 0.10.21
        // Play offered such an engine on any macOS and nothing stopped its install. An environment already on that
        // engine plays as it is (Recipe.macOSAsk).
        if let recipe = gameRecipe(for: item),
           let floor = recipe.macOSAsk(current: engine(for: bottle)?.manifest, bundled: Self.bundledManifests) {
            pendingMacOS = (recipe, floor, item, bottle, renderer)
            return
        }
        // A game with a second route on a preview engine: the player chooses once, and the answer stands.
        if let offer = routeOffer(for: item), Self.firstPreviewRouteAsk(game: offer.recipe.id) {
            pendingPreview = (offer.recipe, bottle, offer.manifest, item, renderer)
            return
        }
        // A recipe pinned to a preview engine this Mac does not see yet: before 0.10.19 Play launched the game here
        // as if the recipe did not exist, which for Microsoft Flight Simulator 2024 was a Rosetta engine it cannot
        // start on. An environment already on that engine counts as the player's choice, and so does one on an
        // earlier revision of its line (the move is offered just below); any other asks first.
        if fixRecipe(for: item) == nil, let offer = previewOffer(for: item) {
            if let current = engine(for: bottle), EngineManifest.satisfies(current: current.manifest, wanted: offer.manifest)
                || EngineChannels.runsLine(current: current.manifest, of: offer.manifest) {
                Self.optInPreview(offer.manifest.id)
                play(item, renderer: renderer, windowsBuild: windowsBuild)
            } else {
                pendingPreview = (offer.recipe, bottle, offer.manifest, item, renderer)
            }
            return
        }
        // An environment on an earlier revision of the preview line its game's recipe now pins (Microsoft Flight
        // Simulator 2024 set up on r3 when its recipe moved to r5, 2026-10-19). The engine ask further down comes only
        // before a recipe is applied, so nothing else would offer the revision the database verifies now. Asked once
        // per environment and revision; the environment's Engine setting can move it any time after.
        if let recipe = fixRecipe(for: item), !recipe.isOptIn, bottle.settings.recipes.contains(recipe.id),
           let engine = engine(for: bottle),
           let wanted = recipe.previewRevisionToOffer(current: engine.manifest, known: Self.knownManifests),
           Self.firstPreviewMoveAsk(bottle: bottle.name, engine: wanted.id) {
            pendingPreviewMove = (recipe, bottle, engine.manifest, wanted, item, renderer)
            return
        }
        // A game whose recipe was applied before variables were scoped still has them bottle-wide,
        // where every other program inherits them (highball#198). Move them to the game once; the
        // launch below then carries them for this game only, and the log says what moved. Then the
        // game's variables follow its recipe as the database has it now, so a fix that changed or
        // dropped one reaches environments set up before it (highball-db#115, #356).
        if let recipe = fixRecipe(for: item), bottle.settings.recipes.contains(recipe.id) {
            var settings = bottle.settings
            let moved = HighballKit.Recipe.scopeLeakedEnvironment(of: recipe, in: &settings)
            let synced = HighballKit.Recipe.syncScopedEnvironment(of: recipe, in: &settings)
            let rendererChanged = HighballKit.Recipe.syncGameRenderer(of: recipe, in: &settings)
            if !moved.isEmpty || !synced.isEmpty || rendererChanged {
                bottle.settings = settings
                try? bottle.save()
                if !moved.isEmpty {
                    appendLog("\(item.title): \(moved.joined(separator: ", ")) now applies to this game only, not to everything in \(bottle.name).")
                }
                if !synced.isEmpty {
                    appendLog("\(item.title): the fix's variables now match the database (\(synced.joined(separator: ", "))).")
                }
                refresh()
            }
        }
        // An opt-in fix is the owner's call from the page, never Play's: it helps some Macs and
        // breaks others (RaceRoom's newer Direct3D 9, highball-db#60). Play leaves it alone.
        if let recipe = fixRecipe(for: item), !recipe.isOptIn,
           !bottle.settings.recipes.contains(recipe.id) || !recipe.artifactsPresent(driveC: bottle.driveC, steamGames: gamesByBottle[bottle.name] ?? []),
           let engine = engine(for: bottle) {
            // The engine comes first, whatever the steps: a recipe of plain notes that names r7
            // used to auto-apply on r5 and launch there, so nobody was ever offered the engine
            // the game was verified on (Red Dead's and CS:GO's case).
            if let wanted = recipe.engineToOffer(current: engine.manifest, known: Self.knownManifests) {
                pendingEngine = (recipe, bottle, wanted, item, environmentFit(for: recipe, besides: bottle, item: item))
                return
            }
            if let missing = recipe.engineUnknown(current: engine.manifest, known: Self.knownManifests) {
                pendingUpdate = (recipe, missing, (item, bottle, renderer))
                return
            }
            if recipe.isAutoApplicable {
                // The tweaks it brings along count too: a driver setting needs the environment restarted.
                let driverSettings = recipe.changesDriverSettings
                    || recipe.missingRequiredTweaks(applied: bottle.settings.recipes, resolve: { Self.recipe($0) })
                        .contains(where: \.changesDriverSettings)
                Task { @MainActor in
                    var runner = RecipeRunner(paths: paths, engine: engine, bottle: bottle)
                    if let notes = try? await runner.apply(recipe, resolve: { Self.recipe($0) }) {
                        logLines.append("applied the \(recipe.title) fix")
                        for n in notes { logLines.append("note: \(n)") }
                    }
                    if driverSettings {
                        await restartForDriverSettings(engine: engine, bottle: runner.bottle)
                    } else if recipe.changesLaunchEnvironment {
                        // A running Steam keeps the environment it started with; the game we are
                        // about to launch through it would never see the recipe's settings. Only
                        // the client stops: other programs in the environment keep running.
                        try? await WineRunner(paths: paths, engine: engine, bottle: bottle).stopSteam()
                        logLines.append("stopped the Steam client so the new settings apply to this launch")
                    }
                    refresh()
                    let fresh = bottles.first { $0.name == bottleName } ?? runner.bottle
                    launch(item, in: fresh, renderer: renderer)
                }
                return
            }
            // A heavy fix is a step, not a question (UX plan §3.5): the page listed it with its
            // cost, Play runs it on the strip with Stop available, and the done row offers Play
            // as the next thing rather than firing a launch long after anyone stopped watching.
            applyRecipe(recipe.id, to: bottle, then: DoneState(
                title: String(format: L("%@ installed"), recipe.title),
                ctaTitle: String(format: L("Play %@"), item.title),
                cta: { [weak self, renderer] in
                    guard let self, let fresh = self.bottles.first(where: { $0.name == bottleName }) else { return }
                    self.launch(item, in: fresh, renderer: renderer)
                }))
            return
        }
        // A recipe applied before it gained a dependency: the tweaks it requires now and this environment lacks are
        // applied before the launch, since Play applies a recipe once (Microsoft Flight Simulator 2024's flight
        // controls tweak for environments set up on 0.10.22 and earlier, highball#397).
        if let recipe = fixRecipe(for: item), !recipe.isOptIn, bottle.settings.recipes.contains(recipe.id),
           let engine = engine(for: bottle) {
            let missing = recipe.missingRequiredTweaks(applied: bottle.settings.recipes, resolve: { Self.recipe($0) })
            if !missing.isEmpty, missing.allSatisfy(\.isAutoApplicable) {
                Task { @MainActor in
                    var runner = RecipeRunner(paths: paths, engine: engine, bottle: bottle)
                    for tweak in missing {
                        if let notes = try? await runner.apply(tweak, resolve: { Self.recipe($0) }) {
                            logLines.append("applied \(tweak.title), which \(recipe.title) now needs")
                            for n in notes { logLines.append("note: \(n)") }
                        }
                    }
                    if missing.contains(where: \.changesDriverSettings) {
                        await restartForDriverSettings(engine: engine, bottle: runner.bottle)
                    } else if missing.contains(where: \.changesLaunchEnvironment) {
                        try? await WineRunner(paths: paths, engine: engine, bottle: runner.bottle).stopSteam()
                        logLines.append("stopped the Steam client so the new settings apply to this launch")
                    }
                    refresh()
                    let fresh = bottles.first { $0.name == bottleName } ?? runner.bottle
                    launch(item, in: fresh, renderer: renderer)
                }
                return
            }
        }
        launch(item, in: bottle, renderer: renderer)
    }

    /// After a recipe or tweak wrote a driver's settings (Recipe.changesDriverSettings). Wine's drivers read them
    /// when the environment starts, so the environment stops before the launch when, the Steam client aside, only
    /// Wine's own processes run in it, and the launch starts it again with the new settings. Programs the owner
    /// started keep running, and the log says to stop the environment once.
    private func restartForDriverSettings(engine: InstalledEngine, bottle: Bottle) async {
        guard ProcessTable.liveServer(forPrefix: bottle.url) != nil else { return }
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        try? await runner.stopSteam()
        // Steam's web helpers can outlive the client by a moment.
        for _ in 0..<10 where !ProcessTable.isIdle(prefix: bottle.url) { try? await Task.sleep(for: .milliseconds(500)) }
        if ProcessTable.isIdle(prefix: bottle.url) {
            _ = try? runner.kill()
            logLines.append("stopped \(bottle.name) so Wine's drivers start with the new settings")
        } else {
            logLines.append("\(bottle.name) has programs running, so its drivers keep their old settings until it stops (Stop all processes)")
        }
    }

    private func launch(_ item: LibraryItem, in bottle: Bottle, renderer requested: Renderer? = nil) {
        // Resolve against the bottle after a fix has run. The first launch then sees the
        // same game mode as later ones, and a skipped or failed fix contributes no new mode.
        // An engine that cannot run it must not be found out by Wine (#61: a fix recipe had set
        // D3DMetal on a bottle whose engine had no licence accepted, and every launch in it
        // died with "missing renderer"). A licence is asked for here, once, in context; a mode
        // the engine simply lacks degrades to one it has, and the log says so.
        let entry = gameDB.entry(for: item)
        let gameOverride = rendererOverride(for: item)
        let pinned = item.pinID.flatMap { id in bottle.settings.pins.first { $0.id == id } }
        let pinMode = pinned?.renderer
        // `renderer` is the request, `handed` the mode Play decided, the row's included (PlayMode). Every store was
        // given `renderer`, so a row's mode reached the game page and the licence ask and never a launch but Steam's,
        // which works the row out itself by app id. PlayMode.given(to:) says which one each launch gets.
        var renderer = bottle.settings.launchRenderer(for: entry, requested: requested, gameOverride: gameOverride, pin: pinMode)
        var handed = renderer
        if let engine = engine(for: bottle) {
            // A program that needs Direct3D 12 cannot run on DXMT, DXVK or Wine's Direct3D, so a
            // mode that has it takes over before the launch, and the log says so (Farming
            // Simulator 22 stopped at "Shader model 6.0 is required" on DXMT, highball#139;
            // Unreal 5 titles stop before their menu, highball#138). A per-game choice and a
            // row's verified mode stand; an environment's explicit mode stands too, except for a
            // program it cannot run at all (Forza Horizon 6 on a DXMT environment, 2026-10-06).
            let mode = bottle.settings.playMode(for: entry, requested: requested, gameOverride: gameOverride, pin: pinMode,
                                                engine: engine, programNeedsDirect3D12: { self.programNeedsDirect3D12(item) })
            if case let .direct3D12(replacing) = mode.reason {
                let kept = bottle.settings.rendererExplicit ? " \(bottle.name) keeps \(GamePageCopy.plainName(replacing)) for everything else." : ""
                appendLog("\(item.title) needs Direct3D 12 and \(GamePageCopy.plainName(replacing)) has none, playing with \(GamePageCopy.plainName(mode.wanted)).\(kept)")
            }
            renderer = mode.request
            handed = mode.handed
            switch mode.wanted.availability(in: engine) {
            case .available:
                break
            case .needsLicence:
                pendingD3DMetal = D3DMetalAsk(item: item, engine: engine, reason: mode.reason,
                                              programNeedsDirect3D12: { self.programNeedsDirect3D12(item) })
                return
            case .notShipped, .needsMacOS:
                // The mode the game's recipe names comes first: the per-game mode a player chose on another route
                // follows the game to an engine that lacks it (D3DMetal, on the native arm64 line).
                let named = [bottle.settings.launchRenderer(for: entry, pin: pinMode), fixRecipe(for: item)?.renderer]
                    .compactMap { $0 }.first { $0.availability(in: engine) == .available }
                let instead = named ?? Renderer.fallback(for: mode.wanted, in: engine)
                appendLog("\(item.title): \(mode.wanted.unavailableReason(in: engine) ?? "") Playing with \(GamePageCopy.plainName(instead)).")
                renderer = instead
                handed = instead
            }
        }
        recordPlay(item)
        if !FunnelLog.records(in: paths.logs).contains(where: { $0.event == .firstLaunch }) { funnel(.firstLaunch) }
        let playsAsGOGGame = pinned.map { gogItem(standingFor: $0, in: bottle) != nil } ?? false
        let given = PlayMode.given(to: item.source, playsAsGOGGame: playsAsGOGGame, request: renderer, handed: handed)
        switch item.source {
        case .steam:
            guard let game = (gamesByBottle[bottle.name] ?? []).first(where: { $0.appid == item.steamAppID }) else { return }
            launchGame(game, in: bottle, renderer: given)
        case .epic:
            guard let game = epicOwned.first(where: { $0.app_name == item.epicAppName }) else { return }
            epicPlay(game, in: bottle, renderer: given,
                     throughEpicLauncherStandIn: fixRecipe(for: item)?.requires?.contains("rockstar") == true)
        case .gog:
            gogPlay(item, in: bottle, renderer: given)
        case .pin:
            guard let pin = pinned else { return }
            launch(pin: pin.launching(with: given), in: bottle)
        case .battlenet:
            guard let game = battleNetGame(for: item, in: bottle.name) else { return }
            launchBattleNetGame(game, item: item, in: bottle, renderer: given)
        }
    }

    /// Reads each bottle's owned Steam games off the main thread: appinfo.vdf runs to megabytes
    /// on a large library. Only a full refresh does this; the library changes rarely.
    func steamOwnedRefresh() {
        let bottles = self.bottles
        Task.detached { [weak self] in
            let owned = Dictionary(bottles.map { ($0.name, SteamOwnedLibrary.games(in: $0)) }, uniquingKeysWith: { a, _ in a })
            // Whose games, per environment's Steam: its accounts (newest sign-in first), the games
            // that appeared while only one of them had signed in, and who is signed in now, else
            // who signed in last.
            var accountsByBottle: [String: [SteamAccount]] = [:], early: [Int: UInt64] = [:], signedIn: [String: UInt64] = [:]
            for bottle in bottles {
                guard let root = SteamLibrary.steamRoot(of: bottle) else { continue }
                let known = SteamAccounts.known(steamRoot: root)
                accountsByBottle[bottle.name] = known
                let appeared = Dictionary((owned[bottle.name] ?? []).compactMap { g in g.cachedAt.map { (g.appid, $0) } }, uniquingKeysWith: min)
                early.merge(SteamAccounts.earlyArrivals(appeared, firstSignIns: SteamAccounts.firstSignIns(steamRoot: root))) { a, _ in a }
                signedIn[bottle.name] = SteamAccounts.signedIn(bottleURL: bottle.url) ?? known.first?.id
            }
            await MainActor.run { [accountsByBottle, early, signedIn] in
                guard let self else { return }
                self.steamOwnedLibraryLoaded = true
                if accountsByBottle != self.steamAccountsByBottle {
                    self.steamAccountsByBottle = accountsByBottle
                    self.steamAccounts = SteamAccounts.everyAccount(byBottle: accountsByBottle)
                }
                if early != self.steamEarlyArrivals { self.steamEarlyArrivals = early }
                self.noteNewSteamGames(owned.mapValues { Set($0.map(\.appid)) }, signedIn: signedIn)
                guard owned != self.steamOwnedByBottle else { return }
                self.steamOwnedByBottle = owned
                self.steamCloudByAppID = Dictionary(owned.values.joined().map { ($0.appid, $0.steamCloud) }, uniquingKeysWith: { a, b in a || b })
                self.macAppInfoByAppID = Dictionary(owned.values.joined().map { ($0.appid, $0.macBuild) },
                                                    uniquingKeysWith: { a, _ in a })
                self.rebuildLibrary()
            }
        }
    }

    @ObservationIgnored private var steamLibrarySignatures: [String: String] = [:]

    func steamLibraryMayHaveChanged(_ bottle: String, signature: String) {
        guard steamLibrarySignatures[bottle] != signature else { return }
        steamLibrarySignatures[bottle] = signature
        steamOwnedRefresh()
    }

    @ObservationIgnored private var steamInstallSignatures: [String: String] = [:]

    /// The client watch's backstop for the install watcher: a running Steam's install records
    /// changed, so the installed games are read again whether or not the watcher heard it
    /// (highball#286, a finished install whose page kept offering Install).
    func steamInstallsMayHaveChanged(_ bottle: String, signature: String) {
        guard steamInstallSignatures[bottle] != signature else { return }
        steamInstallSignatures[bottle] = signature
        refreshSteamInstalls()
    }

    /// Hands an owned Steam game to its bottle's Steam, whose own dialog asks where to put it:
    /// a running client takes the steam:// URL; otherwise Steam starts as its pin does (with
    /// the sync its window needs) and receives it as an argument. Nothing is automated.
    func installSteamGame(_ item: LibraryItem) {
        guard item.source == .steam, let appid = item.steamAppID,
              let bottle = item.bottleName.flatMap({ name in bottles.first { $0.name == name } }) ?? defaultBottle,
              let engine = engine(for: bottle) else { return }
        // An environment without Steam (one made by an older "New environment", which left Steam
        // out) gets Steam first, then the same button installs the game. It used to run a
        // steam.exe that was not there and blame an older Highball (2026-10-06).
        guard steamInstalled(in: bottle) else {
            appendLog("\(item.title): Steam is not installed in \(bottle.name) yet, installing it first")
            applyRecipe("steam", to: bottle, then: DoneState(
                title: String(format: L("Steam is installed in %@"), bottle.name),
                ctaTitle: String(format: L("Install %@"), displayTitle(item)),
                cta: { [weak self] in self?.installSteamGame(item) }))
            return
        }
        let url = "steam://install/\(appid)"
        appendLog("\(item.title): asking Steam to install it (\(url))")
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        // The recipe's own Steam pin carries the environment Steam's window needs (sync off);
        // a plain one stands in when the bottle has none.
        let steam = SteamLibrary.steamExecutable(of: bottle)
        var pin = bottle.settings.pins.first(where: isSteamUI)
            ?? Pin(name: "Steam", path: Pin.storagePath(for: steam, driveC: bottle.driveC))
        pin.arguments.append(url)
        Task { [weak self] in
            if (try? await runner.forwardToRunningSteam([url])) == nil {
                self?.launch(pin: pin, in: bottle)
            }
        }
    }

    /// Epic installs into the item's resolved bottle, else the selected one, else the first — a
    /// menu in the detail view refines it, never a modal prerequisite. Steam hands off to Steam.
    func install(_ item: LibraryItem) {
        if item.source == .steam { installSteamGame(item); return }
        if item.source == .gog {
            guard let target = item.bottleName.flatMap({ name in bottles.first { $0.name == name } }) ?? defaultBottle else { return }
            gogInstall(item, in: target)
            return
        }
        guard item.source == .epic,
              let game = epicOwned.first(where: { $0.app_name == item.epicAppName }) else { return }
        guard let target = item.bottleName.flatMap({ name in bottles.first { $0.name == name } }) ?? defaultBottle else { return }
        epicInstall(game, in: target)
    }

    private func recordPlay(_ item: LibraryItem) {
        libraryStore.recordPlay(id: item.id, bottle: item.bottleName)
        libraryPlays[item.id] = LibraryStore.PlayRecord(lastPlayedAt: Date(), bottle: item.bottleName)
        rebuildLibrary()
    }

    /// The environment the player chose for a game in the engine ask becomes its home (LibraryStore.makeHome), so the
    /// tile, the game page and Play go there from now on. Not a play: the date the library shows stays.
    private func makeHome(_ item: LibraryItem, in environment: String) {
        libraryPlays[item.id] = libraryStore.makeHome(id: item.id, bottle: environment, shownLastPlayed: item.lastPlayed)
    }

    // Custom covers (Phase 3): local images only, chosen by the user.
    var coverStore: CoverStore { CoverStore(paths: paths) }
    /// Bumped when a cover changes so tiles reload their local image.
    var coverVersion = 0

    func chooseCover(for item: LibraryItem) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = String(format: L("Choose a cover image for %@"), item.title)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setCover(for: item, from: url)
    }

    func setCover(for item: LibraryItem, from url: URL) {
        do { try coverStore.setCover(for: item.id, from: url); coverVersion += 1 }
        catch { fail(error) }
    }

    /// Takes a dropped image as a game's cover, so nobody has to walk a file browser for it
    /// (highball#175). A file is read from disk; an image dragged out of a browser arrives as
    /// bytes with no file, and is taken too. Returns whether anything was claimed, which is what
    /// SwiftUI uses to decide if the drop was ours.
    @discardableResult
    func acceptCoverDrop(_ providers: [NSItemProvider], for item: LibraryItem) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in self.setCover(for: item, from: url) }
            }
            return true
        }
        guard let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            guard let data else { return }
            Task { @MainActor in
                do { try self.coverStore.setCover(for: item.id, imageData: data); self.coverVersion += 1 }
                catch { self.fail(error) }
            }
        }
        return true
    }

    func resetCover(for item: LibraryItem) {
        coverStore.clearCover(for: item.id)
        coverVersion += 1
    }

    // Epic (via Legendary; see EpicStore)
    var epicSignedIn = false
    var epicOwned: [EpicStore.Game] = []
    /// app_name → install_path. Legendary's install state is global; which bottle a game
    /// lives in is decided by its path, via epicInstalled(_:in:). (The old Set-of-names
    /// showed Play in bottles that had no files.)
    var epicInstalls: [String: String] = [:]
    var epicLoading = false
    private var epicFetchInFlight = false
    var showEpicSignIn = false

    // GOG (via gogdl and comet; see GOGStore)
    var gogSignedIn = false
    var gogAccountName: String?
    /// The account's games, plus any GOG game installed in an environment that the account list
    /// does not name (an offline installer's, while signed out), looked up in GOG's database.
    var gogGames: [GOGStore.Game] = []
    /// What each environment holds, read from the goggame-<id>.info files on disk.
    var gogInstalledByBottle: [String: [GOGStore.InstalledGame]] = [:]
    /// GOG Mac builds in the Mac games folder, by GOG id (GOGMac).
    var gogMacInstalled: [String: GOGStore.MacInstalledGame] = [:]
    var gogLoading = false
    private var gogFetchInFlight = false
    var showGOGSignIn = false
    var gogSettings = GOGSettings()
    /// A cloud-save conflict waiting for the player's choice (GOGSaves.Outcome.conflict).
    var gogSaveConflict: GOGSaveConflict?

    /// A Windows program awaiting the run/pin choice (from drag-drop, the File menu, or the button).
    var pendingRun: URL?
    /// The environment a dropped program runs in: the page it was dropped on, else the default.
    var pendingRunBottle: String?

    /// A Windows program double-clicked in Finder, or opened with Highball from Open With
    /// (issue #90). Same dialog as a dropped or chosen file: run it in the default environment,
    /// or run and keep it in Programs. Anything that is not a program says so instead of doing nothing.
    func openFile(_ url: URL) {
        if Self.isDiscImage(url) { openDiscImage(url, in: nil); return }
        guard ["exe", "msi", "bat"].contains(url.pathExtension.lowercased()) else {
            fail(HighballError.failed(String(format: L("'%@' isn't a Windows program. Highball opens .exe, .msi and .bat files."), url.lastPathComponent)))
            return
        }
        if pendingRun == url { return }   // macOS can deliver the same open twice
        refresh()
        pendingRunBottle = nil
        pendingRun = url
        NSApp.activate(ignoringOtherApps: true)
    }

    func chooseProgramToRun(in bottle: String? = nil) {
        let panel = NSOpenPanel()
        panel.title = L("Choose a Windows program")
        panel.allowedContentTypes = [.exe, .msi, .bat, UTType(filenameExtension: "iso")].compactMap { $0 }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if Self.isDiscImage(url) { openDiscImage(url, in: bottle); return }
        pendingRunBottle = bottle; pendingRun = url
    }

    /// A disc image (.iso), as old games and their installers often come: Highball mounts it the
    /// way a double-click in Finder would and asks for the program on it, then runs that like any
    /// other (highball#184, a player dropped "Chrome (Poland).iso" and only got an error). Wine
    /// sees the mounted disc under /Volumes like any other drive.
    static func isDiscImage(_ url: URL) -> Bool { url.pathExtension.lowercased() == "iso" }

    func openDiscImage(_ image: URL, in bottle: String?) {
        Task { [weak self] in
            let mounted = await Task.detached { () -> Result<URL, Error> in
                do {
                    let out = try Shell.capture("/usr/bin/hdiutil", ["attach", "-readonly", "-plist", image.path])
                    // macOS 27 prints a deprecation warning before the plist on the same stream.
                    let xml = out.range(of: "<?xml").map { String(out[$0.lowerBound...]) } ?? out
                    guard let data = xml.data(using: .utf8),
                          let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                          let entities = plist["system-entities"] as? [[String: Any]],
                          let point = entities.compactMap({ $0["mount-point"] as? String }).first else {
                        throw HighballError.failed(String(format: L("macOS could not open '%@' as a disc."), image.lastPathComponent))
                    }
                    return .success(URL(fileURLWithPath: point, isDirectory: true))
                } catch { return .failure(error) }
            }.value
            await MainActor.run {
                guard let self else { return }
                switch mounted {
                case let .failure(error): self.fail(error)
                case let .success(disc):
                    self.appendLog("mounted \(image.lastPathComponent) at \(disc.path)")
                    let panel = NSOpenPanel()
                    panel.title = L("Choose the program on the disc")
                    panel.message = L("Usually the disc's setup or install program.")
                    panel.directoryURL = disc
                    panel.allowedContentTypes = [.exe, .msi, .bat].compactMap { $0 }
                    panel.allowsMultipleSelection = false
                    NSApp.activate(ignoringOtherApps: true)
                    guard panel.runModal() == .OK, let program = panel.url else { return }
                    self.pendingRunBottle = bottle
                    self.pendingRun = program
                }
            }
        }
    }

    let paths = HighballPaths()
    /// The chosen data location whose drive is not connected (#24): shown instead of the library,
    /// never as a first run, so nothing gets reinstalled onto the internal disk by mistake.
    var homeUnavailable: URL? { paths.unavailableConfiguredHome }
    /// A location chosen in Settings, waiting for the move to be confirmed.
    var pendingHome: URL?

    /// Settings › Environments › Change…: a folder that can hold an environment, checked before
    /// anything moves. A network share is allowed and warned about, not refused.
    func chooseHome() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = L("Use this folder")
        panel.message = L("Highball will keep its engines and environments in this folder. Pick a drive with room to spare: Highball checks the folder before moving anything, and says so if the drive cannot hold an environment.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let folder = URL(fileURLWithPath: url.path, isDirectory: true)
        if let why = HighballPaths.locationProblem(folder) { errorMessage = why; return }
        if folder.standardizedFileURL == paths.home.standardizedFileURL { return }
        pendingHome = folder
    }

    /// Moves everything, records the location, then relaunches: the running app keeps its old paths.
    func moveHome(to target: URL) {
        pendingHome = nil
        let source = paths.home
        runBusy(String(format: L("Moving Highball's data to %@"), target.lastPathComponent),
                expected: L("as long as copying your games takes; nothing is removed until the copy checks out"),
                done: DoneState(title: L("Moved. Highball needs a relaunch to use the new location."), ctaTitle: L("Relaunch"), cta: { Self.relaunch() })) { [self] in
            try await Task.detached {
                try HomeMove.move(from: source, to: target) { name, copied, items in
                    Task { @MainActor in self.reportHomeCopy(name: name, copied: copied, items: items) }
                }
                try HighballPaths.setConfiguredHome(target)
            }.value
            await MainActor.run { self.appendLog("data moved to \(target.path)") }
        }
    }

    /// Back to the default location, with the data, from the unavailable-drive screen or Settings.
    func useDefaultHome() {
        let target = HighballPaths.defaultHome
        if paths.home.standardizedFileURL == target.standardizedFileURL || !paths.hasData {
            try? HighballPaths.setConfiguredHome(nil); Self.relaunch(); return
        }
        pendingHome = nil
        runBusy(L("Moving Highball's data back to the default location"), done: DoneState(title: L("Moved. Highball needs a relaunch."), ctaTitle: L("Relaunch"), cta: { Self.relaunch() })) { [self] in
            try await Task.detached {
                try HomeMove.move(from: self.paths.home, to: target) { name, copied, items in
                    Task { @MainActor in self.reportHomeCopy(name: name, copied: copied, items: items) }
                }
                try HighballPaths.setConfiguredHome(nil)
            }.value
        }
    }

    /// File count in the stage line so a tree of tiny files is not stuck on "0 MB".
    private func reportHomeCopy(name: String, copied: Int64, items: Int) {
        stage = items <= 0
            ? String(format: L("Copying %@…"), name)
            : items == 1
                ? String(format: L("Copying %@ — 1 file"), name)
                : String(format: L("Copying %@ — %d files"), name, items)
        lastOutputAt = Date()
        if let last = transferSamples.last, copied < last.bytes { transferSamples = [] }
        transferSamples.append(.init(bytes: copied, at: Date()))
        if transferSamples.count > 40 {
            transferSamples.removeFirst(transferSamples.count - 40)
        }
        transferRate = ActivityText.rate(transferSamples)
        busyProgress = Transfer(received: copied, total: nil)
    }

    static func relaunch() {
        let bundle = Bundle.main.bundleURL.path
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The path goes in as $0, not into the script: a folder named with $ or " would break it.
        p.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$0\"", bundle]
        try? p.run()
        NSApp.terminate(nil)
    }
    /// This Mac's chip, read once: the game page compares it with the chip a verdict was taken on.
    let machineChip = Machine.chip()
    var engineStore: EngineStore { EngineStore(paths: paths) }
    var bottleStore: BottleStore { BottleStore(paths: paths) }

    private var prunedLogsThisRun = false

    /// Re-reads the launchers' install records when they change (a download starting or
    /// finishing in an open Steam window), so the library follows without a relaunch.
    @ObservationIgnored private var installWatcher: DirectoryWatcher?

    @ObservationIgnored private var installDirectories = InstallWatchDirectories(windowsSteam: [], other: [])

    private func watchInstallDirectories() {
        if installWatcher == nil {
            installWatcher = DirectoryWatcher { [weak self] paths in
                guard let self else { return }
                if self.installDirectories.affectsOnlyWindowsSteam(paths) { self.refreshSteamInstalls() }
                else { self.refreshInstalledGames() }
            }
        }
        // Epic and GOG share drive_c/Games. A Mac Steam library can also point at a bottle's library.
        installDirectories = InstallWatchDirectories(
            windowsSteam: bottles.flatMap(SteamLibrary.steamappsDirectories(of:)),
            other: bottles.flatMap { GOGStore.installRoots(driveC: $0.driveC) } + MacSteam.steamappsDirectories())
        installWatcher?.watch(installDirectories.directories)
    }

    /// The cheap part of `refresh`: installed games only. Runs on every install-record change,
    /// so it must not spawn per call beyond legendary's install list and one off-main scan for
    /// GOG Mac builds (of which only the newest result counts), and never touches the
    /// directories it watches.
    func refreshInstalledGames() {
        refreshSteamInstalls()
        refreshBattleNetInstalls()
        let mac = MacSteam.installedGames()
        if mac != macSteamGames { macSteamGames = mac; rebuildLibrary() }
        refreshEpicInstalls()
        refreshGOGInstalls()
    }

    /// The Windows Steam part of `refreshInstalledGames`, without legendary, so the client watch
    /// can run it every few seconds of a long download for the price of a few directory reads.
    func refreshSteamInstalls() {
        watchInstallDirectories()
        let games = Dictionary(bottles.map { ($0.name, SteamLibrary.games(in: $0)) }, uniquingKeysWith: { a, _ in a })
        if games != gamesByBottle {
            gamesByBottle = games
            reconcileNativeGameFeatures()
            forgetProgramExecutables()
            rebuildLibrary()
        }
    }

    /// Re-reads what Battle.net installed in each bottle. Its own watcher calls this when the update
    /// agent rewrites its records, which it does often during a download, so it reads two small
    /// files per bottle and nothing else.
    @ObservationIgnored private var battleNetWatcher: DirectoryWatcher?

    func refreshBattleNetInstalls() {
        if readBattleNetInstalls() { forgetProgramExecutables(); rebuildLibrary() }
    }

    /// The reading part, for `refresh` too, which rebuilds the library itself. True on a change.
    @discardableResult private func readBattleNetInstalls() -> Bool {
        if battleNetWatcher == nil { battleNetWatcher = DirectoryWatcher { [weak self] in self?.refreshBattleNetInstalls() } }
        battleNetWatcher?.watch(bottles.map(BattleNetLibrary.agentDirectory(of:)))
        let games = Dictionary(bottles.map { ($0.name, BattleNetLibrary.games(in: $0)) }, uniquingKeysWith: { a, _ in a })
        guard games != battleNetByBottle else { return false }
        battleNetByBottle = games
        return true
    }

    /// The Battle.net game a library item stands for, in the environment the item is homed in.
    func battleNetGame(for item: LibraryItem, in bottleName: String? = nil) -> BattleNetGame? {
        guard let code = item.battleNetProduct, let name = bottleName ?? item.bottleName else { return nil }
        return battleNetByBottle[name]?.first { $0.productCode == code }
    }

    private func refreshEpicInstalls() {
        guard epicSignedIn, !epicFetchInFlight else { return }
        epicFetchInFlight = true
        Task.detached { [store = epicStore] in
            guard let installed = try? store.installedGames() else {
                await MainActor.run { self.epicFetchInFlight = false }
                return
            }
            let archs = Self.macArchs(installed)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.epicFetchInFlight = false
                defer { self.offerKeptEpicSaves() }
                guard self.applyEpicInstalls(installed, archs: archs) else { return }
                self.forgetProgramExecutables()
                self.rebuildLibrary()
            }
        }
    }

    func refresh() {
        forgetProgramExecutables()
        if !prunedLogsThisRun {
            prunedLogsThisRun = true
            let n = LogPruner.prune(directory: paths.logs)
            if n > 0 { appendLog("pruned \(n) old log file(s)") }
        }
        // Facts a newer bundled manifest states about an installed engine reach its installed
        // manifest here, before the engines are read (the r11/r12 Direct3D 9 rule, highball#198).
        engineStore.adoptKnownFacts(known: Self.knownManifests)
        engines = (try? engineStore.installedEngines()) ?? []
        lsfgShimDirs = Dictionary(engines.compactMap { e in e.resolveLsfgShimDir().map { (e.id, $0) } }, uniquingKeysWith: { a, _ in a })
        bottles = (try? bottleStore.list()) ?? []
        let pins = Set(bottles.flatMap { bottle in
            bottle.settings.pins.map { PlayLink.Target.pin(bottle: bottle.name, id: $0.id).libraryID }
        })
        if pins != shortcutPins {
            shortcutPins = pins
            shortcuts = shortcuts.filter { $0.key == $0.value.libraryID }
            refreshShortcutIndex()
        }
        damagedBottles = (try? bottleStore.damaged()) ?? []
        needsOnboarding = engines.isEmpty && homeUnavailable == nil   // an unplugged drive is not a first run
        rosettaInstalled = Self.rosettaWorks()
        // An existing install can lose Rosetta (two Macs did after the macOS 27 update, #101 and
        // #106) and onboarding is the only place that used to install it. Offer it here instead,
        // and only while an engine that needs it is installed: the arm64 line never does.
        rosettaMissing = !rosettaInstalled && engines.contains { $0.manifest.requiresRosetta }
        setupInstallsRosetta = !rosettaInstalled && Self.bundledEngineRequiresRosetta
        // Drop a selection whose bottle is gone, not merely a nil one: a delete that threw after
        // the bottle had in fact been removed (the losing side of a race) left the selection
        // pinned to a name nothing could resolve.
        if let sel = selectedBottle, !bottles.contains(where: { $0.name == sel }) { selectedBottle = nil }
        if selectedBottle == nil { selectedBottle = bottles.first?.name }
        // Never trap on duplicate names (a Finder-duplicated bottle crashed the app at launch — issue #13).
        gamesByBottle = Dictionary(bottles.map { ($0.name, SteamLibrary.games(in: $0)) }, uniquingKeysWith: { a, _ in a })
        reconcileNativeGameFeatures()
        watchInstallDirectories()
        macSteamGames = MacSteam.installedGames()
        readBattleNetInstalls()
        startSteamClientWatch()
        startDiscordWatch()
        startMacLaunchWatch()
        libraryPlays = libraryStore.load()
        libraryOverrides = libraryStore.rendererOverrides()
        libraryLaunchArgs = libraryStore.launchArguments()
        libraryDisplays = libraryStore.displayChoices()
        hiddenItems = libraryStore.hiddenIDs()
        includeMacSteam = libraryStore.includesMacSteam
        loadLibraryCache()
        rebuildLibrary()
        steamOwnedRefresh()
        finishEpicSwitches { [self] in epicRefresh() }
        gogRefresh()
        maybeAutoUpdateEngine()
        if gameDB.byAppID.isEmpty {
            var dirs: [URL] = []
            if let res = Bundle.main.resourceURL { dirs.append(res.appending(path: "db-games")) }
            if let root = Self.repoRoot {
                dirs.append(root.deletingLastPathComponent().appending(path: "highball-db/db/games"))
            }
            gameDB = GameDB(directories: dirs)
        }
    }

    private func reconcileNativeGameFeatures() {
        for bottle in bottles {
            guard let engine = engine(for: bottle) else { continue }
            let installed = Set((gamesByBottle[bottle.name] ?? []).map(\.appid))
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            Task {
                do {
                    try await runner.clearUnsupportedNativeFeatures()
                    if engine.manifest.nativeGameIdentity == true && !engine.manifest.isNativeARM64 {
                        try await SteamGameIdentity.shared.pruneUninstalled(in: bottle, installed: installed)
                    }
                } catch { appendLog("Could not reconcile native game settings for \(bottle.name): \(error.localizedDescription)") }
            }
        }
    }

    func engine(for bottle: Bottle) -> InstalledEngine? {
        (try? engineStore.engine(bottle.settings.engineID)) ?? defaultEngine
    }

    /// The manifest of a bottle's engine among the engines already read, nil when it is not installed. For a view, which
    /// must not read the disk: the engine ask names the revision from it when both engines share a line, and names the
    /// engine an environment that already fits is on.
    func installedManifest(for bottle: Bottle) -> EngineManifest? {
        engines.first { $0.id == bottle.settings.engineID }?.manifest
    }

    /// The engine new bottles get and the sidebar shows: the one the bundled manifest names when
    /// it is installed, else the newest installed (numeric-aware id order). Without this, an
    /// engine update would leave two engines side by side and `engines.first` would keep
    /// picking the old one.
    var defaultEngine: InstalledEngine? {
        EngineStore.defaultEngine(installed: engines, bundledID: Self.bundledManifestID)
    }

    static var bundledManifestID: String? {
        guard let url = bundledManifest, let m = try? EngineManifest.load(from: url) else { return nil }
        return m.id
    }

    /// The bundled manifest when it names an engine that is not installed yet while another one
    /// is: an engine update is available. New installs never see this (onboarding installs the
    /// bundled engine directly).
    var engineUpdate: EngineManifest? {
        guard !engines.isEmpty, let url = Self.bundledManifest,
              let m = try? EngineManifest.load(from: url),
              // An installed copy missing its Wine files counts as not installed: it fails every
              // launch (highball#118), and installing it again over itself is the repair.
              !engines.contains(where: { $0.id == m.id && $0.isComplete }),
              // An install set up on the other architecture (the native line, where Rosetta could not
              // be installed: highball#413) has nothing the bundled engine would update.
              engines.contains(where: { $0.manifest.arch == m.arch }) else { return nil }
        return m
    }

    /// Installs the bundled engine next to the current one. Bottles move to it only when the Wine
    /// build is unchanged (a component-only update, like r1's MoltenVK): nothing to re-run, nothing
    /// that can regress. When the Wine build differs, every bottle stays on its engine and the
    /// old engine stays installed as long as any bottle runs on it; the owner switches a bottle
    /// from its settings, one at a time, and can switch back. New bottles get the new engine.
    /// Licenses already accepted on the old engine carry over; the download cache makes an
    /// update cost only the components that actually changed.
    func updateEngine() {
        guard let manifest = engineUpdate, let old = defaultEngine else { return }
        let oldID = old.id
        let accepted = Set(engines.flatMap { $0.manifest.acceptedLicenses ?? [] })
        let title = String(format: L("Updating engine to %@"), manifest.id)
        runBusy(title, expected: L("usually a few minutes"),
                done: DoneState(title: L("Engine updated"), ctaTitle: nil, cta: nil),
                stop: .cancelTask(label: L("Stop"))) { [self] in
            await MainActor.run { self.engineSwitchStep = .download }
            let fresh = try await engineStore.install(manifest, accepted: accepted) { name, received, total in
                Task { @MainActor in self.reportDownload(name, received: received, total: total) }
            }
            await MainActor.run { self.appendLog("engine \(fresh.id) installed") }
            // Whether the prefix survives is a question about THIS bottle's engine, not about the
            // default engine's own step. Comparing old (the previous default) to fresh moved a
            // bottle sitting on a different Wine build across builds whenever the default's own
            // update happened to be component-only: on 2026-09-09 a 0.8.9 build walked bottles
            // from the Wine 11 engine onto its Wine 10 default because r1 to r2 was same-Wine.
            let installedNow = try engineStore.installedEngines()
            let known = Self.knownManifests
            let shipped = Set(known.flatMap { $0.components.keys })
            // Bottles whose engine offers something the new default does not (the GPTK 4 line's
            // D3DMetal 4): they go to their own line's newest revision instead, after this loop.
            var leftBehind: [(Bottle, InstalledEngine)] = []
            for var bottle in try bottleStore.list() where bottle.settings.engineID != fresh.id {
                guard let bottleEngine = installedNow.first(where: { $0.id == bottle.settings.engineID }) else {
                    await MainActor.run { self.appendLog("bottle '\(bottle.name)' stays on \(bottle.settings.engineID): that engine is not installed here, so this build cannot tell whether its Wine matches") }
                    continue
                }
                guard EngineStore.canMoveBottle(on: bottleEngine.manifest, to: fresh.manifest) else {
                    await MainActor.run { self.appendLog("bottle '\(bottle.name)' stays on \(bottle.settings.engineID): the new engine has a different Wine build; switch it from the bottle's settings when you want") }
                    continue
                }
                let lost = EngineStore.componentsLost(from: bottleEngine.manifest, to: fresh.manifest, shipped: shipped)
                guard lost.isEmpty else {
                    await MainActor.run { self.appendLog("bottle '\(bottle.name)' stays on \(bottle.settings.engineID) for now: \(fresh.id) does not carry its \(lost.joined(separator: ", "))") }
                    leftBehind.append((bottle, bottleEngine))
                    continue
                }
                let runnerOld = WineRunner(paths: paths, engine: bottleEngine, bottle: bottle)
                try? runnerOld.kill()
                try? await Task.sleep(for: .seconds(2))
                bottle.settings.engineID = fresh.id
                if !bottle.supportsDLSS(engine: fresh) { bottle.settings.dlssEnabled = false }
                try bottle.save()
                await MainActor.run { self.appendLog("bottle '\(bottle.name)' moved to \(fresh.id) (same Wine, no prefix refresh needed)") }
            }
            for (stayed, bottleEngine) in leftBehind {
                var bottle = stayed
                guard let next = EngineStore.successor(for: bottleEngine.manifest, among: known, shipped: shipped) else { continue }
                let target: InstalledEngine
                if let have = try engineStore.installedEngines().first(where: { $0.id == next.id && $0.isComplete }) {
                    target = have
                } else {
                    target = try await engineStore.install(next, accepted: accepted) { name, received, total in
                        Task { @MainActor in self.reportDownload(name, received: received, total: total) }
                    }
                }
                let runnerOld = WineRunner(paths: paths, engine: bottleEngine, bottle: bottle)
                try? runnerOld.kill()
                try? await Task.sleep(for: .seconds(2))
                bottle.settings.engineID = target.id
                try bottle.save()
                await MainActor.run { self.appendLog("bottle '\(bottle.name)' moved to \(target.id), the newer revision of its own engine (same Wine, nothing it had is lost)") }
            }
            // Clean up only the engine this update superseded. Anything else stays, including an
            // engine this build has never heard of: a newer Highball may have installed it, and
            // deleting it throws away a 300 MB download and strands every bottle on it.
            let referenced = Set(try bottleStore.list().map(\.settings.engineID))
            if let stale = EngineStore.engineToRemoveAfterUpdate(
                oldID: oldID, freshID: fresh.id, referencedIDs: referenced,
                installed: try engineStore.installedEngines()) {
                try? FileManager.default.removeItem(at: stale.root)
                await MainActor.run { self.appendLog("old engine \(stale.id) removed (no bottle uses it)") }
            }
            if referenced.contains(oldID) {
                await MainActor.run { self.appendLog("engine \(oldID) kept: bottles still run on it") }
            }
        }
    }

    /// Moves one bottle to another installed engine, on its owner's request. Re-runs the Windows
    /// first boot only when the Wine build differs (the same rule as an engine update), then the
    /// per-bottle setup that boot resets. Switching back is the same call the other way.
    func moveBottle(_ bottle: Bottle, to target: InstalledEngine, done: DoneState? = nil) {
        guard bottle.settings.engineID != target.id, !busy else { return }
        let title = String(format: L("Moving '%@' to %@"), bottle.name, target.id)
        runBusy(title, expected: L("a minute or two when the Windows setup re-runs"),
                done: done ?? DoneState(title: L("Engine switched"), ctaTitle: nil, cta: nil)) { [self] in
            try await performMove(bottle, to: target)
        }
    }

    /// The move itself, shared by the two entry points and run inside their single busy sheet.
    /// The bottle is re-read from disk right before the write: the caller's copy may be minutes
    /// old (an engine download ran in between) and saving it would revert edits made meanwhile.
    /// The source engine is resolved strictly: when its directory is gone, nothing is known
    /// about the Wine that built the prefix, so the prefix is refreshed.
    private func performMove(_ stale: Bottle, to target: InstalledEngine) async throws {
        guard var bottle = try? bottleStore.get(stale.name) else { throw HighballError.invalid("bottle '\(stale.name)' no longer exists") }
        guard bottle.settings.engineID != target.id else { return }
        guard bottle.settings.engineID == stale.settings.engineID else {
            throw HighballError.invalid("the engine for '\(bottle.name)' changed during the switch")
        }
        let sourceID = bottle.settings.engineID
        engineSwitchStep = .stopPrograms
        let source = try? engineStore.engine(sourceID)
        if let source {
            let runnerOld = WineRunner(paths: paths, engine: source, bottle: bottle)
            try? runnerOld.kill()
            try await Task.sleep(for: .seconds(2))
        }

        // The review reads the saved engine ID to determine success. Keep the target
        // in memory until setup succeeds so a failed refresh can be retried.
        if EngineManifest.needsPrefixRefresh(from: source?.manifest, to: target.manifest) {
            stage = String(format: L("Refreshing bottle '%@'"), bottle.name)
            engineSwitchStep = .windowsSetup
            bottle.settings.engineID = target.id
            let runner = WineRunner(paths: paths, engine: target, bottle: bottle)
            try await BottleStore.refreshPrefix(runner: runner, bottle: bottle)
        }
        try Task.checkCancellation()
        var latest = try bottleStore.get(bottle.name)
        guard latest.settings.engineID == sourceID else {
            throw HighballError.invalid("the engine for '\(bottle.name)' changed during the switch")
        }
        latest.settings.engineID = target.id
        if !latest.supportsDLSS(engine: target) { latest.settings.dlssEnabled = false }
        try latest.save()
        appendLog("bottle '\(bottle.name)' moved to \(target.id)")
    }

    /// What to put in front of the user when something throws. Interpolating an NSError dumps
    /// its domain, code, userInfo and a pointer address, with the one readable sentence buried
    /// in the middle — that is what a failed delete looked like in #38.
    static func message(for error: Error) -> String {
        if let known = error as? HighballError { return known.description }
        return (error as NSError).localizedDescription
    }

    /// Retries anything a previous purge could not remove. Free when `.trash` is empty, which
    /// is the normal case, so a leftover with a transient cause clears itself at the next launch.
    func sweepTrash() {
        let store = bottleStore
        Task.detached { store.sweepTrash() }
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > 400 { logLines.removeFirst(logLines.count - 400) }
        lastOutputAt = Date()
        if let s = ProgressParser.stage(for: line) {
            stage = s
            if s.hasPrefix("Step ") { stageHint = "" }  // a new step retires the old hint
        }
        // Recipe slow-hints ("[dotnet48] hint: takes 20-40 min…") ride the same log stream.
        if let h = ProgressParser.hint(for: line) { stageHint = h }
    }

    /// Set by a busy operation that ends by handing over to a question instead of its done row.
    private var busyDoneOverride: DoneState?

    /// Runs one long operation on the activity strip. The strip is the surface: the log sheet
    /// opens only from its Details button (or `showLogSheet` for the rare case that needs it).
    private func runBusy(_ title: String, expected: String? = nil, showLogSheet: Bool = false,
                         done: DoneState? = nil, stop: BusyStop? = nil, cleanup: (() -> Void)? = nil,
                         _ work: @escaping () async throws -> Void) {
        // One busy operation at a time: a second call would reset the sheet's state under the
        // first and end it early when the second finishes (found in review, 2026-09-04).
        guard !busy else { return }
        busy = true; busyTitle = title; stage = ""; stageHint = ""; logLines = []; showLog = showLogSheet
        busyStartedAt = Date(); busyExpected = expected; lastOutputAt = nil; doneState = nil; busyDoneOverride = nil
        busyStop = stop; busyProgress = nil; transferRate = nil; transferSamples = []; stopRequested = false
        busyTask = Task {
            // On failure, dismiss the log sheet ourselves: SwiftUI defers the error alert
            // until the sheet closes, so a stuck sheet showed "Done" over a failed install
            // and hid the alert until the user clicked Close (issues #27/#28).
            do {
                try await work()
                let d = busyDoneOverride ?? done ?? DoneState(title: L("Done"), ctaTitle: nil, cta: nil)
                doneState = d.silent ? nil : d
            } catch {
                showLog = false
                if title == L("Setting up Highball"), !stopRequested {
                    let bytes = busyProgress.map { " at \($0.received / 1_048_576) MB" } ?? ""
                    if let u = error as? URLError { funnel(.downloadFailed, detail: "URLError \(u.code.rawValue)\(bytes)") }
                    else if case HighballError.checksumMismatch = error { funnel(.downloadFailed, detail: "checksum mismatch") }
                    else if busyProgress == nil, engines.isEmpty { funnel(.extractFailed, detail: String(describing: type(of: error))) }
                }
                if stopRequested || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    // The user stopped it: a result, not a failure, and no alert.
                    doneState = DoneState(title: stop?.stoppedTitle ?? L("Stopped."), ctaTitle: nil, cta: nil)
                    appendLog("stopped by the user")
                } else {
                    // A retry is the same operation with the same closure; the sheet's own state
                    // resets when runBusy starts again.
                    fail(error, retry: { [weak self] in self?.runBusy(title, expected: expected, showLogSheet: showLogSheet, done: done, stop: stop, cleanup: cleanup, work) })
                }
            }
            cleanup?()
            let repairAfterStop = stopRequested ? stop?.bottleToRepair : nil
            busy = false; busyStop = nil; busyProgress = nil; transferRate = nil; busyTask = nil
            refresh()
            if let bottle = repairAfterStop, let fresh = bottles.first(where: { $0.name == bottle.name }) {
                repairBottle(fresh)
            }
        }
    }

    /// Throws once the player pressed Stop. For a step after detached work, which runs on through
    /// a cancel: checked on the main task, and on `stopRequested` too, since a Stop that kills the
    /// environment first cancels only once the kill returns.
    private func checkStopped() throws {
        try Task.checkCancellation()
        if stopRequested { throw CancellationError() }
    }

    /// The strip's Stop button. What it does depends on the operation (see `BusyStop`); the
    /// operation's own error path then reads as "stopped", never as a failure.
    func stopBusy() {
        guard busy, let stop = busyStop else { return }
        stopRequested = true
        switch stop {
        case .cancelTask:
            busyTask?.cancel()
        case .killBottle(let bottle, _), .killBottleThenRepair(let bottle, _):
            guard let engine = engine(for: bottle) else { busyTask?.cancel(); return }
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            // kill waits on the wineserver: off the main thread, then end this busy work (the
            // task captured now, not whatever runs when the kill returns).
            let task = busyTask
            Task.detached {
                try? runner.kill()
                task?.cancel()
            }
        }
    }

    /// Feeds the strip from a component download: a plain stage, moving bytes, a measured rate.
    private func reportDownload(_ name: String, received: Int64, total: Int64?) {
        let total = (total ?? 0) > 0 ? total : nil
        recordTransfer(received: received, total: total)
        stage = String(format: L("Downloading %@"), name)
        if let total, received >= total {
            appendLog("downloaded \(name), verifying and unpacking…")
            busyProgress = nil; transferRate = nil; transferSamples = []
        }
    }

    /// Moving bytes and the rate measured from them, for the strip's bar and numbers.
    private func recordTransfer(received: Int64, total: Int64?) {
        if let last = transferSamples.last, received < last.bytes { transferSamples = [] }   // next component
        transferSamples.append(.init(bytes: received, at: Date()))
        if transferSamples.count > 40 { transferSamples.removeFirst(transferSamples.count - 40) }
        transferRate = ActivityText.rate(transferSamples)
        busyProgress = Transfer(received: received, total: total)
    }

    /// The size legendary announced for the Epic download in progress, nil until it does.
    private var epicDownloadTotal: Int64?

    /// legendary prints the download's size, then how much has arrived about once a second. The
    /// strip shows them as it does an engine download's: bar, bytes and measured rate, never
    /// legendary's own time estimate, which stays in Details (ActivityText predicts nothing,
    /// highball#287).
    private func reportEpicDownload(_ line: String) {
        if let total = EpicStore.downloadSize(inLegendaryLine: line) {
            epicDownloadTotal = total > 0 ? total : nil
        } else if busy, let received = EpicStore.downloaded(inLegendaryLine: line) {
            recordTransfer(received: received, total: epicDownloadTotal)
        }
    }

    // MARK: Actions

    /// The name of the environment Highball makes for everyone; bottles stay a power feature.
    static let defaultEnvironmentName = "Games"

    /// First launch, one button (UX plan §3.2): Rosetta if the Mac lacks it, the engine
    /// download, then one Windows environment, all on the strip with Stop. No licence question
    /// here: D3DMetal is asked for at the first game that needs it.
    func getStarted() {
        guard let manifestURL = Self.bundledManifest else {
            fail(HighballError.failed(L("No engine manifest is bundled. Reinstall Highball."))); return
        }
        runBusy(L("Setting up Highball"),
                expected: L("usually 5–15 minutes"),
                done: DoneState(title: L("Highball is ready"), ctaTitle: nil, cta: nil),
                stop: .cancelTask(label: L("Stop"))) { [self] in
            funnel(.installStarted)
            var manifest = try EngineManifest.load(from: manifestURL)
            if manifest.requiresRosetta, !rosettaInstalled {
                await MainActor.run { self.stage = L("Installing Rosetta, Apple's compatibility layer") }
                do {
                    try await Self.installRosetta()
                    await MainActor.run { self.rosettaInstalled = true; self.appendLog("Rosetta installed") }
                } catch {
                    // An engine this install sees that needs no Rosetta (the native line, with the
                    // preview key) sets the Mac up instead of a dead end (highball#413).
                    guard engines.isEmpty, let native = EngineStore.startingEngineWithoutRosetta(known: Self.knownManifests) else { throw error }
                    let id = native.id
                    await MainActor.run { self.appendLog("Rosetta could not be installed, so setup uses \(id), which runs without it") }
                    manifest = native
                }
            }
            if engines.isEmpty {
                _ = try await engineStore.install(manifest, accepted: []) { name, received, total in
                    Task { @MainActor in self.reportDownload(name, received: received, total: total) }
                }
                await MainActor.run { self.appendLog("engine installed"); self.funnel(.installCompleted); self.refresh() }
            }
            if bottles.isEmpty, let engine = defaultEngine {
                await MainActor.run { self.stage = L("Preparing your Windows environment"); self.busyExpected = L("about 90 seconds") }
                _ = try await bottleStore.create(name: Self.defaultEnvironmentName, engine: engine)
                await MainActor.run { self.appendLog("environment ready"); self.funnel(.environmentCreated); self.selectedBottle = Self.defaultEnvironmentName }
            }
        }
    }

    /// Whether Intel code runs on this Mac: an actual Intel program is executed rather than a
    /// file looked for, because a Mac on macOS 27 reported "Bad CPU type in executable" on every
    /// Wine launch while the old file check said Rosetta was there (issue #101).
    nonisolated static func rosettaWorks() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/arch")
        p.arguments = ["-x86_64", "/usr/bin/true"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// `softwareupdate` installs Rosetta for a normal user on Apple silicon; when it cannot,
    /// the error names the one command that does, so the recovery card can show it.
    static func installRosetta() async throws {
        let out = try await Task.detached { () -> (Int32, String) in
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/softwareupdate")
            p.arguments = ["--install-rosetta", "--agree-to-license"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            try p.run(); p.waitUntilExit()
            return (p.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }.value
        let installed = rosettaWorks()
        guard out.0 == 0 || installed else {
            let said = out.1.trimmingCharacters(in: .whitespacesAndNewlines)
            // "Rosetta 2 update is not available" comes back when macOS cannot load Apple's update
            // catalog at all; running the same command in Terminal then fails the same way (highball#413).
            if said.localizedCaseInsensitiveContains("is not available") || said.localizedCaseInsensitiveContains("software update server") {
                throw HighballError.failed(String(format: L("macOS could not get Rosetta from Apple's software update server. Check that this Mac can reach Apple's servers (a VPN, firewall or content filter can block them, and so can a managed Mac's settings), then press Get started again. (%@)"), String(describing: said.suffix(200))))
            }
            throw HighballError.failed(String(format: L("Rosetta did not install. In Terminal, run: softwareupdate --install-rosetta --agree-to-license, then press Get started again. (%@)"), String(describing: said.suffix(200))))
        }
    }

    /// The environment new games go into: the one named Games, else the first with Steam, else the
    /// first. A Steam in Program Files (x86) is looked for before one its installer put in Program
    /// Files (highball#695), so the environment whose Steam was the one found before keeps the role.
    var defaultBottle: Bottle? {
        bottles.first { $0.name == Self.defaultEnvironmentName }
            ?? bottles.first { steamInstalled(in: $0) && !SteamLibrary.isInProgramFiles($0) }
            ?? bottles.first { steamInstalled(in: $0) }
            ?? bottles.first
    }

    /// Makes the default environment for a Mac that has the engine but no bottle yet.
    func makeDefaultEnvironment() {
        guard let engine = defaultEngine else {
            fail(HighballError.failed(L("No engine is installed yet. Restart Highball to finish setup."))); return
        }
        guard !busy else { return }   // already preparing; the strip shows it
        runBusy(L("Preparing your Windows environment"), expected: L("about 90 seconds"),
                done: DoneState(title: L("Highball is ready"), ctaTitle: nil, cta: nil)) { [self] in
            _ = try await bottleStore.create(name: Self.defaultEnvironmentName, engine: engine)
            await MainActor.run { self.selectedBottle = Self.defaultEnvironmentName }
        }
    }

    /// Installs Steam into the default environment and opens its window (the "Where are your
    /// games?" card). Steam's own first start follows, on the strip.
    /// Opens a launcher's window if it is installed in the default environment, else installs it.
    /// The launcher's pin is named by its short label (see BottleView.launcherMeta / recipes).
    func openOrInstallLauncher(_ id: String, short: String) {
        guard let bottle = defaultBottle else { makeDefaultEnvironment(); return }
        let fresh = bottles.first { $0.name == bottle.name } ?? bottle
        if let pin = installedLauncherPin(id, short: short, in: fresh) {
            launch(pin: pin, in: fresh)
        } else {
            applyRecipe(id, to: fresh)
        }
    }

    func launcherInstalled(_ id: String) -> Bool {
        guard let bottle = defaultBottle, let short = BottleView.launcherMeta.first(where: { $0.id == id })?.short else { return false }
        return installedLauncherPin(id, short: short, in: bottle) != nil
    }

    /// A launcher counts as installed when its recipe is recorded and its program is there. The
    /// record alone said Open over an EA app whose install had been stopped or rolled back, and
    /// the tile then only ever started a missing program and never offered the installer again
    /// (highball#861). A recorded launcher whose program is gone installs again from its tile.
    /// A Steam its installer put in Program Files has no record when 0.10.30 to 0.10.32 installed it:
    /// the install ended with "Steam wasn't installed" and saved neither the recipe nor its pin
    /// (highball#695). It counts as installed when the library card says so (`steamInstalled`), and
    /// the tile opens it instead of running the installer over a working client. A Steam in (x86)
    /// decides by its record, as before.
    func installedLauncherPin(_ id: String, short: String, in bottle: Bottle) -> Pin? {
        if bottle.settings.recipes.contains(id),
           let pin = bottle.settings.pins.first(where: { $0.name.lowercased().hasPrefix(short.lowercased().prefix(5)) }),
           FileManager.default.fileExists(atPath: pin.executableURL(driveC: bottle.driveC).path) { return pin }
        if id == "steam", SteamLibrary.isInProgramFiles(bottle), steamInstalled(in: bottle) {
            return Pin(name: "Steam", path: Pin.storagePath(for: SteamLibrary.steamExecutable(of: bottle), driveC: bottle.driveC))
        }
        return nil
    }

    func installSteam() {
        guard let bottle = defaultBottle else { makeDefaultEnvironment(); return }
        if steamInstalled(in: bottle) {   // already there: open it, never run the installer again
            launch(pin: Pin(name: "Steam", path: Pin.storagePath(for: SteamLibrary.steamExecutable(of: bottle), driveC: bottle.driveC)), in: bottle)
            return
        }
        applyRecipe("steam", to: bottle, then: DoneState(
            title: L("Steam is installed"), ctaTitle: L("Open Steam"),
            cta: { [weak self] in
                guard let self, let fresh = self.bottles.first(where: { $0.name == bottle.name }) else { return }
                self.launch(pin: Pin(name: "Steam", path: Pin.storagePath(for: SteamLibrary.steamExecutable(of: fresh), driveC: fresh.driveC)), in: fresh)
            }))
    }

    /// The launcher shortcut never installs Steam or picks a different environment.
    var defaultSteamBottle: Bottle? {
        guard let bottle = defaultBottle, steamInstalled(in: bottle) else { return nil }
        return bottle
    }

    /// The other environments with a Steam of their own, by name. The toolbar's Open Steam only
    /// ever opened the default environment's, so a game living in another one could not reach its
    /// Steam from there (highball#537); these are offered beside it.
    var otherSteamBottles: [Bottle] {
        bottles.filter { $0.name != defaultBottle?.name && !deletingBottles.contains($0.name) && steamInstalled(in: $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func steamLauncherTitle(in bottle: Bottle) -> String {
        steamClients.contains(bottle.name) ? L("Show Steam") : L("Open Steam")
    }

    /// Steam counts as installed when its steam.exe is a Windows executable, not merely a file: an
    /// empty or truncated one, the leftover of an interrupted self-update, showed Open Steam and
    /// then a crash alert proposing another graphics mode (highball#245). Now the row offers the
    /// installer again, which writes a fresh client over it and keeps the rest of the folder. The
    /// steam.exe is the one in Program Files (x86), else in Program Files where Steam's installer
    /// sometimes puts it (SteamLibrary.isInstalled, highball#695).
    func steamInstalled(in bottle: Bottle) -> Bool {
        SteamLibrary.isInstalled(in: bottle)
    }

    /// A game the row says needs D3DMetal, on an engine where it is not enabled yet: Play asks
    /// once, in context, with the consequence from the row (UX plan §3.5, canvas "Asked in
    /// context"). Nothing downloads; the files are in the engine and accepting flips the flag.
    /// Its message and its other mode both come from why Play wants D3DMetal (D3DMetalAsk).
    var pendingD3DMetal: D3DMetalAsk?

    /// A launcher whose recipe names another engine (the EA app needs the Wine 11 tree, #60),
    /// about to be installed into an environment on a different Wine build. Nothing downloads
    /// or re-runs the Windows setup without asking: the ask offers a new environment on that
    /// engine (other programs untouched) or moving this one.
    /// `item` is the game Play was starting, nil when a fix's own button asked. `fit` is an
    /// environment already on the right engine that the ask offers first, worked out when the
    /// ask is raised: reading engines from disk inside the alert kept it from ever showing.
    var pendingEngine: (recipe: HighballKit.Recipe, bottle: Bottle, manifest: EngineManifest, item: LibraryItem?, fit: Bottle?)?
    /// The page a player sees after picking another engine on an environment's page (highball#254).
    /// Only for a switch the player started; the app's own engine questions stay as they are.
    struct EngineTransition: Identifiable {
        let bottleName: String
        let targetID: String
        var id: String { bottleName + ">" + targetID }
    }
    var engineTransition: EngineTransition?
    /// The step a running switch is on, set by the move itself so the page never parses stage text.
    var engineSwitchStep: EngineSwitchPlan.Step?
    /// Whether the last switch the page started finished (true), failed or was stopped (false).
    var engineSwitchSucceeded: Bool?
    /// Debug screenshot runs: the switch page presses its own Switch button (HB_SHOW_ENGINE_SWITCH).
    var debugStartEngineTransition = false
    /// How many other programs an environment has installed, the ones a move would carry onto the
    /// engine too: installed Steam games other than the recipe's own, plus added programs.
    func otherProgramCount(in bottle: Bottle, besides recipe: HighballKit.Recipe) -> Int {
        let own = gameDB.byTitle.values.first { $0.id == recipe.id }?.steam_appid
        let games = (gamesByBottle[bottle.name] ?? []).filter { $0.isInstalled && $0.appid != own }
        return games.count + bottle.settings.pins.count
    }

    /// A recipe naming an engine this build does not ship: the database moved ahead of the
    /// app (The Last Flame's fix needs r11, which 0.9.33 was the first to carry). The ask
    /// points at Check for Updates; `play` is the game Play was launching, so the owner can
    /// still run it without the fix, or nil when the page's own button asked for the fix.
    var pendingUpdate: (recipe: HighballKit.Recipe, engineID: String, play: (item: LibraryItem, bottle: Bottle, renderer: Renderer?)?)?

    /// A game whose recipe pins a preview engine this Mac does not see yet, asked from Play (previewOffer).
    var pendingPreview: (recipe: HighballKit.Recipe, bottle: Bottle, manifest: EngineManifest, item: LibraryItem, renderer: Renderer?)?

    /// The preview ask's way in: that engine is offered on this Mac from now on, and Play goes on to the usual
    /// engine ask, which makes the environment (the game coming along when it can).
    func acceptPreview() {
        guard let pending = pendingPreview else { return }
        pendingPreview = nil
        Self.optInPreview(pending.manifest.id)
        appendLog("\(pending.item.title): the \(pending.manifest.id) preview engine is offered on this Mac from now on")
        // A route lives beside the recipe, so nothing further in Play would ask for its engine.
        if pending.recipe.isPreviewRoute {
            pendingEngine = (pending.recipe, pending.bottle, pending.manifest, pending.item,
                             environmentFit(for: pending.recipe, besides: pending.bottle, item: pending.item))
            return
        }
        play(pending.item, renderer: pending.renderer)
    }

    /// The preview ask's way out that keeps playing: as before the ask existed, on the current engine.
    func playWithoutPreview() {
        guard let pending = pendingPreview else { return }
        pendingPreview = nil
        if pending.recipe.isPreviewRoute {
            appendLog("\(pending.item.title): staying on its current route, without the \(pending.manifest.id) preview engine.")
            play(pending.item, renderer: pending.renderer)
            return
        }
        appendLog("\(pending.item.title): its fix needs the \(pending.manifest.id) preview engine; playing without it.")
        launch(pending.item, in: pending.bottle, renderer: pending.renderer)
    }

    /// A game whose recipe's engine needs a newer macOS than this Mac runs, asked from Play (Recipe.engineMacOSFloor).
    var pendingMacOS: (recipe: HighballKit.Recipe, floor: String, item: LibraryItem, bottle: Bottle, renderer: Renderer?)?

    /// The macOS ask's way out that keeps playing: on the current engine, as before the ask existed.
    func playWithoutMacOSFix() {
        guard let pending = pendingMacOS else { return }
        pendingMacOS = nil
        appendLog("\(pending.item.title): its fix needs macOS \(pending.floor) or later; playing without it.")
        launch(pending.item, in: pending.bottle, renderer: pending.renderer)
    }

    /// An environment on an earlier revision of the preview line its game's recipe pins, asked from Play
    /// (Recipe.previewRevisionToOffer). `current` is the revision the environment runs.
    var pendingPreviewMove: (recipe: HighballKit.Recipe, bottle: Bottle, current: EngineManifest, manifest: EngineManifest,
                             item: LibraryItem, renderer: Renderer?)?

    /// The move's way in: the environment moves to the later revision, after a download when it is new, and the done
    /// row offers Play, which brings the recipe's variables up to date before the launch.
    func acceptPreviewMove() {
        guard let pending = pendingPreviewMove else { return }
        pendingPreviewMove = nil
        let item = pending.item
        moveBottle(pending.bottle, toEngineID: pending.manifest.id, done: DoneState(
            title: L("Engine switched"), ctaTitle: String(format: L("Play %@"), displayTitle(item)),
            cta: { [weak self] in
                guard let self else { return }
                self.refresh()
                self.play(self.libraryItems.first { $0.id == item.id } ?? item)
            }))
    }

    /// The move's way out that keeps playing, on the revision the environment runs. The ask was recorded, so Play
    /// goes straight on.
    func playWithoutPreviewMove() {
        guard let pending = pendingPreviewMove else { return }
        pendingPreviewMove = nil
        play(pending.item, renderer: pending.renderer)
    }

    /// Environments Play offered a later preview revision, as "<environment>\t<engine id>": the ask comes once.
    static let previewMoveAskedKey = "previewMoveAsked"

    /// True the first time for an environment and revision, and records it.
    static func firstPreviewMoveAsk(bottle: String, engine: String) -> Bool {
        let key = "\(bottle)\t\(engine)"
        var asked = UserDefaults.standard.stringArray(forKey: previewMoveAskedKey) ?? []
        guard !asked.contains(key) else { return false }
        asked.append(key)
        UserDefaults.standard.set(asked, forKey: previewMoveAskedKey)
        return true
    }

    /// Whether the game Play started from `bottle` can come along to a new environment as a clone.
    func canCarryGame(_ item: LibraryItem?, from bottle: Bottle) -> Bool {
        guard let item, item.source == .steam, let appid = item.steamAppID,
              let game = (gamesByBottle[bottle.name] ?? []).first(where: { $0.appid == appid }) else { return false }
        return SteamGameCarryOver.canCarry(game, toBottlesRoot: paths.bottles)
    }

    /// The ask's first way out: a new environment on the engine the recipe names, the recipe
    /// applied; the engine downloads first when it is not installed. A new environment starts
    /// without the game, so for a Steam game the done row's button hands it to that environment's
    /// Steam (highball-db#318: the row said "installed" and nothing said what came next).
    func createEnvironment(for recipe: HighballKit.Recipe, on manifest: EngineManifest, item: LibraryItem? = nil) {
        pendingEngine = nil
        guard !busy else { return }
        let name = BottleStore.freeName(BottleStore.safeName(fromTitle: recipe.title), taken: Set(bottles.map(\.name)))
        let accepted = Set(engines.flatMap { $0.manifest.acceptedLicenses ?? [] })
        let done: DoneState
        // The game installed where Play started comes along as a clone when it can (SteamGameCarryOver): no second
        // download, no extra disk, the original untouched. The done row then offers Play; `carried` says what
        // actually happened, so a clone the file system refuses at the last moment still ends in Install.
        let source = item.flatMap { item in bottles.first { $0.name == item.bottleName } }
        let carries = source.map { canCarryGame(item, from: $0) } ?? false
        let carried = CarryFlag()
        if let item, item.source == .steam {
            done = DoneState(title: String(format: L("The %@ environment is ready"), name),
                             ctaTitle: String(format: carries ? L("Play %@") : L("Install %@"), displayTitle(item)),
                             cta: { [weak self] in
                                 guard let self else { return }
                                 if carried.value {
                                     self.refresh()
                                     self.play((self.libraryItems.first { $0.id == item.id } ?? item).homed(in: name))
                                 } else {
                                     self.installSteamGame(item.homed(in: name))
                                 }
                             })
        } else {
            done = DoneState(title: String(format: L("%@ installed"), recipe.title), ctaTitle: nil, cta: nil)
        }
        runBusy(String(format: L("Creating the %@ environment on %@"), name, GamePageCopy.shortEngineName(manifest)),
                expected: L("a download when the engine is new, then a first boot of about 90 seconds"),
                done: done,
                stop: .cancelTask(label: L("Stop"))) { [self] in
            let engine: InstalledEngine
            if let installed = engines.first(where: { $0.id == manifest.id }) {
                engine = installed
            } else {
                engine = try await engineStore.install(manifest, accepted: accepted) { name, received, total in
                    Task { @MainActor in self.reportDownload(name, received: received, total: total) }
                }
                await MainActor.run { self.appendLog("engine \(engine.id) installed"); self.refresh() }
            }
            let bottle = try await bottleStore.create(name: name, engine: engine)
            await MainActor.run { self.appendLog("bottle '\(name)' created on \(engine.id)"); self.refresh() }
            var runner = RecipeRunner(paths: paths, engine: engine, bottle: bottle)
            var notes: [String] = []
            // A Steam game's new environment needs a Steam of its own. The recipe runner never
            // installs a launcher named in `requires` (it only says where the game comes from), so
            // the environment came up empty and its "Install <game>" ran a steam.exe that was not
            // there (2026-10-06, Forza Horizon 6 on an M5 Max). Steam goes in first: its recipe
            // suggests DXMT and its own sync, and the game's recipe applied after it has the last word.
            if item?.source == .steam || (recipe.requires ?? []).contains("steam"),
               !SteamLibrary.isInstalled(in: bottle),
               let steam = Self.recipe("steam") {
                notes += try await runner.apply(steam, resolve: { Self.recipe($0) }) { line in Task { @MainActor in self.appendLog(line) } }
            }
            notes += try await runner.apply(recipe, resolve: { Self.recipe($0) }) { line in Task { @MainActor in self.appendLog(line) } }
            for n in notes { await MainActor.run { self.appendLog("note: \(n)") } }
            if carries, let item, let appid = item.steamAppID, let source,
               let game = SteamLibrary.games(in: source).first(where: { $0.appid == appid }),
               let steam = SteamLibrary.steamRoot(of: runner.bottle) {
                // The new environment's Steam reads the record when it next starts, so it is stopped first; a Steam
                // already running would offer to download the game Play is about to find installed.
                try? await WineRunner(paths: paths, engine: engine, bottle: runner.bottle).stopSteam()
                let outcome = SteamGameCarryOver.carry(game, into: steam.appending(path: "steamapps", directoryHint: .isDirectory))
                await MainActor.run {
                    switch outcome {
                    case .carried:
                        carried.value = true
                        self.appendLog("\(item.title): carried over from '\(source.name)' as a clone, no download and no extra disk space")
                    case .skipped(let why):
                        self.appendLog("\(item.title): not carried over from '\(source.name)': \(why); the new environment's Steam installs it")
                    }
                }
            }
            await MainActor.run {
                // The game Play started for lives here from now on, carried over or still to install, as with an
                // environment that fits (useEnvironment). Without the record the library kept it where it was last
                // played, so the next Play from its page went back to the old environment, and for a preview route
                // launched it there on the old route without a word (highball-db#983). A home holding no copy yet
                // counts once this Steam installs the game (LibraryIndex.build). RouteSwitchHomeTests holds the
                // library side. Nothing tests this call, since the app target has no tests, so keep it here.
                if let item, item.source == .steam { self.makeHome(item, in: bottle.name) }
                self.selectedBottle = name
            }
        }
    }

    /// What the carry-over in createEnvironment did, read by the done row's button.
    @MainActor final class CarryFlag { var value = false }

    /// The update ask's way out that keeps playing: the game launches as it would have before
    /// the recipe existed, on the current engine, and the log says which fix it went without.
    func playWithoutTheFix() {
        guard let pending = pendingUpdate else { return }
        pendingUpdate = nil
        guard let play = pending.play else { return }
        appendLog("\(play.item.title): its fix needs the \(pending.engineID) engine, which this Highball does not ship; playing without it.")
        launch(play.item, in: play.bottle, renderer: play.renderer)
    }

    /// An environment, other than the one Play started from, already on an engine the recipe
    /// accepts: the one the ask's "New environment" made, or one the player moved there. Offered
    /// first by the ask, so pressing Play again never makes a second environment (highball-db#318).
    /// Only for a game Play can reach there: one installed there, or a Steam game its Steam can install.
    func environmentFit(for recipe: HighballKit.Recipe, besides bottle: Bottle, item: LibraryItem?) -> Bottle? {
        guard let item else { return nil }
        let candidates = bottles.filter { b in
            b.name != bottle.name && !deletingBottles.contains(b.name)
                && engine(for: b).map { recipe.engineToOffer(current: $0.manifest, known: Self.knownManifests) == nil } == true
                && (item.otherBottles.contains(b.name) || item.source == .steam)
        }.map { b in
            EnvironmentFit.Candidate(name: b.name, holdsGame: item.otherBottles.contains(b.name),
                                     hasFix: b.settings.recipes.contains(recipe.id))
        }
        return EnvironmentFit.best(candidates).flatMap { c in bottles.first { $0.name == c.name } }
    }

    /// The ask's way out through an environment that already fits: the fix goes in first when it
    /// is missing (for Mirror's Edge Catalyst that is the EA app), then the game plays there, or
    /// that environment's Steam is asked to install it.
    func useEnvironment(_ env: Bottle, for recipe: HighballKit.Recipe, item: LibraryItem) {
        pendingEngine = nil
        let target = item.homed(in: env.name)
        // The chosen environment becomes the game's home. The library put the game wherever it was
        // last played, so the next Play went back to the environment on the wrong engine and the
        // same ask came up every time (highball#537).
        makeHome(item, in: env.name)
        // A Steam game installed where Play started comes along as a clone, as it does into a new
        // environment, instead of being handed to that environment's Steam to download again.
        let source = bottles.first { $0.name == item.bottleName && $0.name != env.name }
        let carries = !target.installed && (source.map { canCarryGame(item, from: $0) } ?? false)
        let next: () -> Void = { [weak self] in
            guard let self else { return }
            if target.installed { self.play(target) }
            else if carries, let source { self.carryAndPlay(item, from: source, into: env) }
            else { self.installSteamGame(target) }
        }
        if !env.settings.recipes.contains(recipe.id) || !recipe.artifactsPresent(driveC: env.driveC, steamGames: gamesByBottle[env.name] ?? []) {
            applyRecipe(recipe.id, to: env, then: DoneState(
                title: String(format: L("%@ installed"), recipe.title),
                ctaTitle: String(format: target.installed ? L("Play %@") : L("Install %@"), displayTitle(item)),
                cta: next))
        } else {
            next()
        }
    }

    /// Clones a Steam game from `source` into `env`'s Steam library and plays it there; hands it to
    /// that Steam to install when the clone is refused. Steam in `env` is stopped first, since a
    /// running client reads the new record only when it starts again.
    private func carryAndPlay(_ item: LibraryItem, from source: Bottle, into env: Bottle) {
        guard let appid = item.steamAppID, let engine = engine(for: env),
              let game = (gamesByBottle[source.name] ?? []).first(where: { $0.appid == appid }),
              let steam = SteamLibrary.steamRoot(of: env) else { installSteamGame(item.homed(in: env.name)); return }
        let paths = paths
        Task { [weak self] in
            try? await WineRunner(paths: paths, engine: engine, bottle: env).stopSteam()
            let outcome = SteamGameCarryOver.carry(game, into: steam.appending(path: "steamapps", directoryHint: .isDirectory))
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                case .carried:
                    self.appendLog("\(item.title): carried over from '\(source.name)' to '\(env.name)' as a clone, no download and no extra disk space")
                    self.refresh()
                    self.play((self.libraryItems.first { $0.id == item.id } ?? item).homed(in: env.name))
                case .skipped(let why):
                    self.appendLog("\(item.title): not carried over from '\(source.name)': \(why); the Steam in '\(env.name)' installs it")
                    self.installSteamGame(item.homed(in: env.name))
                }
            }
        }
    }

    /// The ask's second way out: move the environment itself (the Windows setup re-runs, nothing
    /// installed is lost), then the done row offers the install.
    func moveEnvironment(for recipe: HighballKit.Recipe, bottle: Bottle, to manifest: EngineManifest) {
        pendingEngine = nil
        let done = DoneState(title: L("Engine switched"), ctaTitle: String(format: L("Install %@"), recipe.title), cta: { [weak self] in
            guard let self, let fresh = self.bottles.first(where: { $0.name == bottle.name }) else { return }
            self.applyRecipe(recipe.id, to: fresh)
        })
        moveBottle(bottle, toEngineID: manifest.id, done: done)
    }

    func enableD3DMetalAndPlay() {
        guard let pending = pendingD3DMetal else { return }
        pendingD3DMetal = nil
        acceptGPTK(engine: pending.engine)
        play(pending.item, renderer: .d3dmetal)   // through play, so a fix recipe still applies
    }

    /// The other graphics mode the row recorded as working, when the person declines D3DMetal.
    func playPendingD3DMetal(with renderer: Renderer) {
        guard let item = pendingD3DMetal?.item else { return }
        pendingD3DMetal = nil
        play(item, renderer: renderer)
    }

    /// The engine the licence sheet enables D3DMetal on: the one the ask was about.
    var licenseEngine: InstalledEngine?

    func acceptGPTK(engine: InstalledEngine) {
        do { _ = try engineStore.accept(license: "apple-gptk-license-2023-08-17", engine: engine); refresh() }
        catch { fail(error) }
    }

    func availableEnvironmentName(_ base: String) -> String {
        BottleStore.freeName(BottleStore.safeName(fromTitle: base),
                             taken: Set(bottles.map(\.name) + damagedBottles.map(\.name)))
    }

    /// Shared creation/switch catalog. Only the assigned engine may be added from a hidden
    /// bundled line, so its architecture remains known without exposing other hidden engines.
    func engineChoices(currentID: String? = nil, selectedID: String? = nil, allRevisions: Bool = false) -> [EngineChoice] {
        let bundled = Self.bundledManifests
        var known = Self.knownManifests
        if let currentID, !known.contains(where: { $0.id == currentID }),
           let current = bundled.first(where: { $0.id == currentID }) { known.append(current) }
        return EngineStore.engineChoices(installed: engines, known: known, bundledIDs: Set(bundled.map(\.id)),
                                         currentID: currentID, selectedID: selectedID, allRevisions: allRevisions)
    }

    /// An explicit selection applies to this environment only; nil uses the creation default.
    /// An engine that is not installed downloads first, carrying accepted licences forward.
    func createBottle(name: String, recipeID: String?, engineID: String? = nil, completed: @escaping () -> Void = {}) {
        guard let fallback = defaultEngine else {
            fail(HighballError.failed(L("No engine is installed yet. Reinstall Highball, or restart it to finish setup."))); return
        }
        guard !busy else {
            fail(HighballError.failed(L("Highball is already busy. Wait for the current step to finish, then try again — its progress is on the strip at the bottom of the window."))); return
        }
        let chosen = engineID.flatMap { id in engines.first { $0.id == id } }
        let download = chosen == nil ? engineID.flatMap { id in Self.knownManifests.first { $0.id == id } } : nil
        if let engineID, chosen == nil, download == nil {
            fail(HighballError.failed(String(format: L("Engine %@ is not offered by this version of Highball."), String(describing: engineID)))); return
        }
        let target = chosen?.manifest ?? download ?? fallback.manifest
        guard target.runs(onMacOS: EngineManifest.currentMacOS) else {
            fail(HighballError.failed(String(format: L("This engine requires macOS %@ or later."), target.minMacOS))); return
        }
        let accepted = Set(engines.flatMap { $0.manifest.acceptedLicenses ?? [] })
        runBusy(String(format: L("Creating the %@ environment — first boot takes about 90 seconds"), name),
                done: DoneState(title: String(format: L("The %@ environment is ready"), name), ctaTitle: nil, cta: nil),
                stop: .cancelTask(label: L("Stop"))) { [self] in
            var fresh: InstalledEngine?
            if let download {
                await MainActor.run { self.stage = String(format: L("Downloading engine %@"), download.id) }
                let installed = try await engineStore.install(download, accepted: accepted) { name, received, total in
                    Task { @MainActor in self.reportDownload(name, received: received, total: total) }
                }
                await MainActor.run { self.appendLog("engine \(installed.id) installed"); self.refresh() }
                fresh = installed
            }
            let engine = fresh ?? chosen ?? fallback
            let bottle = try await bottleStore.create(name: name, engine: engine)
            await MainActor.run { self.appendLog("bottle created") }
            if let recipeID, let recipe = Self.recipe(recipeID) {
                var runner = RecipeRunner(paths: paths, engine: engine, bottle: bottle)
                let notes = try await runner.apply(recipe, resolve: { Self.recipe($0) }) { line in Task { @MainActor in self.appendLog(line) } }
                for n in notes { await MainActor.run { self.appendLog("note: \(n)") } }
            }
            await MainActor.run { self.selectedBottle = bottle.name; completed() }
        }
    }

    /// The recipe being applied now, and where, from its first step to its last. A component's
    /// Installed check can pass long before the run ends: winetricks puts .NET Framework 4.8's
    /// clr.dll in place early, then runs Microsoft's compiler services for many minutes.
    var applyingRecipe: (id: String, bottle: String)?

    /// Whether `component` is being installed in `bottle` now: applied itself, or pulled in by the
    /// recipe being applied (a game's fix that requires .NET Framework 4.8) and not yet done. A new
    /// environment's setup runs its recipes without this, so it is not covered.
    func isApplying(_ component: HighballKit.Recipe, in bottle: Bottle) -> Bool {
        guard let applying = applyingRecipe, applying.bottle == bottle.name else { return false }
        if applying.id == component.id { return true }
        guard !bottle.settings.recipes.contains(component.id) else { return false }
        // Through `requires` at any depth, as RecipeRunner applies them.
        var pending = [applying.id], seen = Set<String>()
        while let id = pending.popLast() {
            guard seen.insert(id).inserted, let requires = Self.recipe(id)?.requires else { continue }
            if requires.contains(component.id) { return true }
            pending += requires
        }
        return false
    }

    func applyRecipe(_ id: String, to bottle: Bottle, then done: DoneState? = nil) {
        guard let engine = engine(for: bottle),
              let recipe = Self.recipe(id)?.routed(onEngine: bottle.settings.engineID) else { return }
        if let wanted = recipe.engineToOffer(current: engine.manifest, known: Self.knownManifests) {
            pendingEngine = (recipe, bottle, wanted, nil, nil); return
        }
        if let missing = recipe.engineUnknown(current: engine.manifest, known: Self.knownManifests) {
            pendingUpdate = (recipe, missing, nil); return
        }
        runBusy(String(format: L("Installing %@"), recipe.title),
                done: done ?? DoneState(title: String(format: L("%@ installed"), recipe.title), ctaTitle: nil, cta: nil),
                stop: .killBottleThenRepair(bottle, label: L("Stop and repair")),
                cleanup: { [weak self] in self?.applyingRecipe = nil }) { [self] in
            applyingRecipe = (recipe.id, bottle.name)
            var runner = RecipeRunner(paths: paths, engine: engine, bottle: bottle)
            let notes = try await runner.apply(recipe, resolve: { Self.recipe($0) }) { line in Task { @MainActor in self.appendLog(line) } }
            for n in notes { await MainActor.run { self.appendLog("note: \(n)") } }
        }
    }

    /// Steam's own UI (CEF) hangs under msync/esync, and Wine's sync mode is fixed when the
    /// prefix's wineserver starts. So the Steam window gets a cold start with sync forced off,
    /// while games keep the bottle's (faster) sync. See recipes/launchers/steam.json.
    private func isSteamUI(_ pin: Pin) -> Bool {
        pin.path.lowercased().hasSuffix("steam/steam.exe")
    }

    /// Pins whose launch session is still active — a second click would kill and restart the
    /// wineserver under the live session (issue #13's crash sequence), so it's refused instead.
    private var launchingPins: Set<UUID> = []

    // MARK: Play from outside the app (UX plan §3.9)

    /// A play request that arrived without this install's token: confirm before running.
    var pendingPlayLink: LibraryItem?

    /// A play link whose game is not resolvable yet (Epic still loading), with the moment it
    /// arrived, so a link that names a truly-absent game gives up after a grace period.
    @ObservationIgnored private var deferredPlayLink: (request: PlayLink.Request, at: Date)?

    func open(url: URL) {
        if url.isFileURL { openFile(url); return }
        guard let request = PlayLink.parse(url) else { return }
        refresh()
        if case let .launcher(id) = request.target {
            // A launcher stub (issue #53). Only a link carrying this install's token opens it:
            // a web page cannot start an install through the scheme.
            guard request.token == PlayLink.token(in: paths) else {
                fail(HighballError.failed(L("That launcher link did not come from one of your Highball apps."))); return
            }
            openOrInstallLauncher(id, short: BottleView.launcherMeta.first { $0.id == id }?.short ?? id)
            return
        }
        resolvePlayLink(request)
    }

    private func resolvePlayLink(_ request: PlayLink.Request) {
        // A program its GOG tile now stands for has no tile of its own: a Mac app made for it before
        // still plays it, as the GOG game (launch(pin:)), and does not say it is not in the library.
        if let item = libraryItems.first(where: { $0.id == request.target.libraryID })
            ?? LibraryIndex.pinItem(forLink: request.target, in: libraryItems)
            ?? LibraryIndex.coveredPinItem(forLink: request.target, bottles: bottles, gogInstalledByBottle: gogInstalledByBottle) {
            deferredPlayLink = nil
            if request.token == PlayLink.token(in: paths) { play(item) } else { pendingPlayLink = item }
            return
        }
        // Not there yet. Epic's owned list arrives after refresh() on a cold launch; wait for the
        // next rebuildLibrary. Give up after 20 s so a bad link does not linger forever.
        if let first = deferredPlayLink, Date().timeIntervalSince(first.at) > 20 {
            deferredPlayLink = nil
            fail(HighballError.failed(L("That game is not in this Highball's library.")))
        } else if deferredPlayLink == nil {
            deferredPlayLink = (request, Date())
        }
    }

    private static let shortcutFolderKey = "shortcutFolder"
    var shortcutFolderPath = UserDefaults.standard.string(forKey: AppState.shortcutFolderKey) {
        didSet {
            let defaults = UserDefaults.standard
            var previous = defaults.stringArray(forKey: Self.previousShortcutFoldersKey) ?? []
            if let oldValue, !previous.contains(oldValue) { previous.append(oldValue) }
            defaults.set(previous, forKey: Self.previousShortcutFoldersKey)
            defaults.set(shortcutFolderPath, forKey: Self.shortcutFolderKey)
            refreshShortcutIndex()
        }
    }
    private static let previousShortcutFoldersKey = "previousShortcutFolders"
    var shortcutFolder: URL {
        shortcutFolderPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? MacAppStub.folder()
    }
    private var shortcutFolders: [URL] {
        let previous = UserDefaults.standard.stringArray(forKey: Self.previousShortcutFoldersKey) ?? []
        var seen: Set<String> = []
        return ([shortcutFolder, MacAppStub.folder()] + previous.map { URL(fileURLWithPath: $0, isDirectory: true) })
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
    private let shortcutQueue = DispatchQueue(label: "app.highball.shortcuts", qos: .userInitiated)
    private var shortcuts: [String: MacAppStub.Shortcut] = [:]
    private var shortcutPins: Set<String> = []
    private var removingShortcuts: Set<URL> = []

    init() { refreshShortcutIndex() }

    func refreshShortcutIndex() {
        let folders = shortcutFolders, pins = shortcutPins
        shortcutQueue.async {
            let index = MacAppStub.index(in: folders, currentPins: pins)
            DispatchQueue.main.async {
                if self.shortcutPins == pins { self.shortcuts = index }
            }
        }
    }

    func chooseShortcutFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.directoryURL = shortcutFolder
        panel.prompt = L("Use this folder")
        panel.message = L("Choose where Highball creates new Mac shortcuts.")
        if panel.runModal() == .OK, let url = panel.url { shortcutFolderPath = url.path }
    }

    func hasMacApp(libraryID: String) -> Bool {
        guard let shortcut = shortcuts[libraryID] else { return false }
        return !removingShortcuts.contains(shortcut.app)
    }

    func makeMacApp(for item: LibraryItem) {
        guard let target = PlayLink.target(for: item) else { return }
        writeMacApp(title: item.title, target: target,
                    cover: coverStore.coverURL(for: item.id) ?? item.artworkTall, icon: programIcon(for: item))
    }

    private func writeMacApp(title: String, target: PlayLink.Target, cover: URL?, icon: URL? = nil) {
        let url = PlayLink.url(for: target, token: PlayLink.token(in: paths))
        let folder = shortcutFolder, others = Array(shortcutFolders.dropFirst()), pins = shortcutPins
        shortcutQueue.async {
            do {
                let app = try MacAppStub.write(title: title, libraryID: target.libraryID, url: url, cover: cover,
                                               icon: icon, in: folder, otherFolders: others, currentPins: pins)
                DispatchQueue.main.async {
                    self.refreshShortcutIndex()
                    self.appendLog("made shortcut at \(app.path)")
                    NSWorkspace.shared.activateFileViewerSelecting([app])
                }
            } catch { DispatchQueue.main.async { self.fail(error) } }
        }
    }

    @objc private func showManualSaveCopies() {
        NSWorkspace.shared.open(SaveBackups(root: paths.saveBackups).manualFolder)
    }

    func copyGameSaves(for item: LibraryItem, in bottle: Bottle) {
        guard !busy, !runningSessions.contains(where: { $0.libraryID == item.id }) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = L("Copy saves")
        panel.message = String(format: L("Choose the folder that contains %@’s saves. Quit the game before copying."), item.title)
        let backups = SaveBackups(root: paths.saveBackups)
        let usersInBottle = UserFolders.userDirectories(driveC: bottle.driveC)
        panel.directoryURL = usersInBottle.lazy.flatMap { user in
            EnvironmentSaves.folders.map { user.appending(path: $0, directoryHint: .isDirectory) }
        }.first { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true } ?? bottle.driveC
        if FileManager.default.fileExists(atPath: backups.manualFolder.path) {
            let showCopies = NSButton(title: L("Show saved copies in Finder"), target: self, action: #selector(showManualSaveCopies))
            showCopies.sizeToFit()
            panel.accessoryView = showCopies
            panel.isAccessoryViewDisclosed = true
        }
        guard panel.runModal() == .OK, let source = panel.url,
              !runningSessions.contains(where: { $0.libraryID == item.id }) else { return }

        let candidate = source.resolvingSymlinksInPath().standardizedFileURL.path
        let driveC = bottle.driveC.resolvingSymlinksInPath().standardizedFileURL.path
        let users = driveC + "/users"
        let isTooBroad = candidate == "/" || candidate == users || users.hasPrefix(candidate + "/")
            || usersInBottle.contains {
                $0.resolvingSymlinksInPath().standardizedFileURL.path == candidate
            }
        do { try backups.validateManualSource(source) } catch { fail(error); return }
        guard !isTooBroad else {
            fail(HighballError.failed(L("Choose the game's save folder, not an entire drive or Windows user folder.")))
            return
        }

        runBusy(String(format: L("Copying saves for %@"), item.title), stop: .cancelTask(label: L("Stop"))) {
            async let scan = backups.prepareGameSaveCopy(from: source)
            let plan = try await scan
            try Task.checkCancellation()
            let skipped = String(format: L("Links to folders, missing files or files outside the selected folder will be skipped: %lld."), Int64(plan.skippedLinks))
            guard !plan.isEmpty else {
                let empty = L("The selected folder has no files to copy.")
                throw HighballError.failed(plan.skippedLinks == 0 ? empty : empty + " " + skipped)
            }
            if plan.needsConfirmation {
                let size = ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
                let alert = NSAlert()
                alert.messageText = String(format: L("Copy %@ from %@?"), size, source.lastPathComponent)
                alert.informativeText = L("Saved copies stay on this Mac until you delete them in Finder.")
                if plan.skippedLinks > 0 { alert.informativeText += " " + skipped }
                alert.addButton(withTitle: L("Cancel"))
                alert.addButton(withTitle: L("Copy saves"))
                guard alert.runModal() == .alertSecondButtonReturn else { throw CancellationError() }
            }
            guard !self.runningSessions.contains(where: { $0.libraryID == item.id }) else { throw CancellationError() }
            async let copying = backups.copyGameSaves(plan, title: item.title)
            guard let copy = try await copying else { throw HighballError.failed(L("The selected folder has no files to copy.")) }
            self.appendLog("copied saves for \(item.title) to \(copy.path)")
            self.busyDoneOverride = DoneState(title: L("Save copy created"), ctaTitle: L("Show in Finder"), cta: {
                NSWorkspace.shared.activateFileViewerSelecting([copy])
            })
            NSWorkspace.shared.activateFileViewerSelecting([copy])
        }
    }

    /// The program an item runs: the largest .exe in a Steam or Epic game's folder, a pin's own.
    /// Finding it walks the game's folder, so the answer is kept per item until the next
    /// library refresh: views ask on every evaluation.
    private var executableCache: [String: URL] = [:]
    /// Installed games whose folder holds no program the search recognises, kept for the same
    /// span: without it a page would walk such a folder five levels deep on every evaluation.
    private var executableMisses: Set<String> = []
    /// Both are dropped whenever the install records change, not only at a full refresh: a game's page opened while
    /// the game downloaded found no program yet, and that answer stood until the app restarted, so the per-program
    /// settings, Display mode among them, stayed hidden once the install finished (one way the switch went missing
    /// after a reinstall in highball-db#429).
    private func forgetProgramExecutables() {
        executableCache.removeAll()
        executableMisses.removeAll()
        programsCache.removeAll()
    }

    /// The programs a per-program setting (Display mode) is written for. For a Steam game: what
    /// the environment's Steam starts for it, the programs beside that, then the largest program
    /// found above (GamePrograms, highball#963); for the rest, that program alone. Steam's
    /// app database is read once per item and the answer kept as long as the program's.
    private var programsCache: [String: (write: [URL], read: [URL])] = [:]
    func programExecutables(for item: LibraryItem) -> [URL] { gamePrograms(for: item).write }
    /// The ones the switch reads its state from (GamePrograms.statePrograms): the first of those
    /// and the largest program.
    private func gamePrograms(for item: LibraryItem) -> (write: [URL], read: [URL]) {
        if let hit = programsCache[item.id] { return hit }
        let guess = programExecutable(for: item)
        var write = guess.map { [$0] } ?? []
        if item.source == .steam, let appID = item.steamAppID, let folder = programFolder(for: item),
           let bottle = bottles.first(where: { $0.name == item.bottleName }), let root = SteamLibrary.steamRoot(of: bottle) {
            let launch = (try? SteamAppInfo.read(steamRoot: root, only: [appID]))?[appID]?.windowsLaunchExecutables ?? []
            write = GamePrograms.programs(in: folder, launchExecutables: launch, guess: guess)
        }
        let found = (write: write, read: GamePrograms.statePrograms(write, guess: guess))
        if !write.isEmpty || programFolder(for: item) != nil { programsCache[item.id] = found }
        return found
    }
    func programExecutable(for item: LibraryItem) -> URL? {
        if let hit = executableCache[item.id] { return hit }
        if executableMisses.contains(item.id) { return nil }
        let found = findProgramExecutable(for: item)
        if let found { executableCache[item.id] = found }
        else if programFolder(for: item) != nil { executableMisses.insert(item.id) }
        return found
    }
    private func findProgramExecutable(for item: LibraryItem) -> URL? {
        guard let bottleName = item.bottleName, let bottle = bottles.first(where: { $0.name == bottleName }) else { return nil }
        switch item.source {
        case .steam, .epic, .battlenet:
            return programFolder(for: item).flatMap { PEIcon.bestExecutable(in: $0) }
        case .gog:
            // The file Play runs, so the per-program settings (display mode) apply to the game itself.
            guard let game = gogInstalled(item, in: bottle), let task = game.launchTask(choice: gogSettings.launchChoice[game.id]),
                  let launch = GOGStore.launch(task, in: game) else { return nil }
            return launch.executable
        case .pin:
            return item.pinID.flatMap { id in bottle.settings.pins.first { $0.id == id } }.map { $0.executableURL(driveC: bottle.driveC) }
        }
    }

    /// The native build's place on disk: a GOG Mac build's app, the folder legendary put an Epic
    /// Mac build in, or Steam for Mac's install folder. Nil when no Mac build is installed.
    func macFolder(for item: LibraryItem) -> URL? {
        guard item.installedOnMac else { return nil }
        switch item.source {
        case .gog: return item.gogID.flatMap { gogMacInstalled[$0] }.map { $0.app ?? $0.folder }
        case .epic: return item.epicAppName.flatMap { epicMacInstalls[$0] }.map { URL(fileURLWithPath: $0) }
        case .steam: return macSteamGames.first { $0.appid == item.steamAppID }?.installFolder
        default: return nil
        }
    }

    /// The game's own folder on disk: Steam's install directory, Epic's install path, or the
    /// directory a pinned program lives in. What "Show the game's folder" opens (discussion
    /// #126: mods are folder copies, and the question was where the game is). Nil when the
    /// game is not installed here.
    func programFolder(for item: LibraryItem) -> URL? {
        guard let bottleName = item.bottleName, let bottle = bottles.first(where: { $0.name == bottleName }) else { return nil }
        let folder: URL?
        switch item.source {
        case .steam:
            guard let game = gamesByBottle[bottleName]?.first(where: { $0.appid == item.steamAppID }), !game.installdir.isEmpty else { return nil }
            folder = game.installFolder ?? SteamLibrary.steamFolder(of: bottle).appending(path: "steamapps/common/\(game.installdir)", directoryHint: .isDirectory)
        case .epic:
            folder = item.epicAppName.flatMap { epicInstalls[$0] }.map { URL(fileURLWithPath: $0, isDirectory: true) }
        case .gog:
            folder = gogInstalled(item, in: bottle)?.folder
        case .pin:
            folder = item.pinID.flatMap { id in bottle.settings.pins.first { $0.id == id } }.map { $0.installFolder(driveC: bottle.driveC) }
        case .battlenet:
            folder = battleNetGame(for: item, in: bottleName)?.folder
        }
        guard let folder else { return nil }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue ? folder : nil
    }

    /// The install folders of the library's games in an environment, each with its database row's
    /// id, for a program started there that has no row of its own (LibraryIndex.game(holding:among:),
    /// highball#371). A game homed in another environment counts by its copy in this one. Programs
    /// added by hand are not games here: their folder is wherever their file is.
    func gameFolders(in bottle: Bottle) -> [(folder: URL, gameID: String)] {
        libraryItems.compactMap { item in
            guard item.bottleName == bottle.name || item.otherBottles.contains(bottle.name) else { return nil }
            let folder: URL?
            switch item.source {
            case .steam, .epic, .gog: folder = programFolder(for: item.homed(in: bottle.name))
            case .battlenet: folder = battleNetGame(for: item, in: bottle.name)?.folder
            case .pin: folder = nil
            }
            guard let folder, let id = gameDB.entry(for: item)?.id else { return nil }
            return (folder, id)
        }
    }

    /// Emulated display mode changes for a program (`DisplayModeEmulation`): the bottle's
    /// registry is the state, `registryVersion` makes views re-read it after a write.
    private(set) var registryVersion = 0
    /// user.reg is a megabyte in a used bottle; keep the answer until the file changes.
    private var displayModeCache: [String: (modified: Date, state: DisplayModeEmulation.State)] = [:]
    func displayModeEmulation(in bottle: Bottle, executable exe: URL) -> Bool {
        displayModeState(in: bottle, executables: [exe], reading: [exe]) == .on
    }
    /// For a game's programs: written together (programExecutables), read from the ones
    /// GamePrograms.statePrograms names.
    private func displayModeState(in bottle: Bottle, executables: [URL], reading: [URL]) -> DisplayModeEmulation.State {
        _ = registryVersion
        let modified = Self.userRegModified(bottle)
        let key = Self.displayModeKey(bottle, executables)
        // A write made while the environment runs sits in Wine's server until it saves user.reg,
        // seconds later or at exit, so the file still says off and the box sprang back
        // unchecked (highball-db#350: "it doesn't let me check the box"). What was just written
        // stands until the file is newer than the write.
        if let written = displayModeWritten[key], written.at > modified { return written.on ? .on : .off }
        let cacheKey = key + "#" + reading.map(\.lastPathComponent).joined(separator: "|")
        if let hit = displayModeCache[cacheKey], hit.modified == modified { return hit.state }
        let state = DisplayModeEmulation.state(in: bottle, executables: reading)
        displayModeCache[cacheKey] = (modified, state)
        return state
    }
    private static func displayModeKey(_ bottle: Bottle, _ executables: [URL]) -> String {
        bottle.name + "|" + executables.map(\.lastPathComponent).joined(separator: "|")
    }
    private static func userRegModified(_ bottle: Bottle) -> Date {
        let reg = bottle.url.appending(path: "user.reg")
        return (try? reg.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
    /// What the game's box shows: on, off, or partly on when only some of the programs it reads
    /// have the value (DisplayModeEmulation.State). Nil when the game has no program to set.
    func displayModeEmulation(for item: LibraryItem) -> DisplayModeEmulation.State? {
        guard let bottleName = item.bottleName, let bottle = bottles.first(where: { $0.name == bottleName }) else { return nil }
        let programs = gamePrograms(for: item)
        return programs.write.isEmpty ? nil : displayModeState(in: bottle, executables: programs.write, reading: programs.read)
    }
    @ObservationIgnored private var displayModeWritten: [String: (on: Bool, at: Date)] = [:]
    func setDisplayModeEmulation(_ on: Bool, in bottle: Bottle, executable exe: URL) {
        setDisplayModeEmulation(on, in: bottle, executables: [exe])
    }
    func setDisplayModeEmulation(_ on: Bool, in bottle: Bottle, executables: [URL]) {
        guard let engine = engine(for: bottle), !executables.isEmpty else { return }
        let key = Self.displayModeKey(bottle, executables)
        // The game page's box hands each click to both of its sources (GameDetailView), so the
        // same value asked again while the write for it still stands is that click, not a new one.
        if let written = displayModeWritten[key], written.on == on, written.at > Self.userRegModified(bottle) { return }
        let names = executables.map(\.lastPathComponent).joined(separator: ", ")
        displayModeWritten[key] = (on, Date())
        registryVersion += 1
        Task { @MainActor in
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            do {
                try await DisplayModeEmulation.set(on, in: runner, executables: executables)
                // Wine builds the list of display modes when the environment starts, so the
                // emulated ones appear only after a restart. Nothing is stopped under a game.
                if !sessionRuns(in: bottle) {
                    Task.detached { try? runner.kill() }
                    appendLog("\(names): emulated display mode changes \(on ? "on" : "off") in \(bottle.name); stopped the environment's background processes so its next start lists the modes.")
                } else {
                    appendLog("\(names): emulated display mode changes \(on ? "on" : "off") in \(bottle.name); applies once the game running there has quit and the environment restarts.")
                }
            } catch {
                displayModeWritten[key] = nil
                fail(error, bottle: bottle)
            }
            registryVersion += 1
        }
    }
    func setDisplayModeEmulation(_ on: Bool, for item: LibraryItem) {
        guard let bottleName = item.bottleName, let bottle = bottles.first(where: { $0.name == bottleName }) else { return }
        setDisplayModeEmulation(on, in: bottle, executables: programExecutables(for: item))
    }

    private var nativeGameWindowCache: [String: (modified: Date, mode: NativeGameWindow?)] = [:]
    @ObservationIgnored private var nativeGameWindowWritten: [String: (at: Date, mode: NativeGameWindow)] = [:]

    func supportsNativeGameWindow(for item: LibraryItem) -> Bool {
        guard let bottle = bottles.first(where: { $0.name == item.bottleName }),
              let engine = engines.first(where: { $0.id == bottle.settings.engineID }) ?? defaultEngine else { return false }
        return engine.manifest.nativeGameWindow == true && !engine.manifest.isNativeARM64
    }

    func nativeGameWindow(for item: LibraryItem) -> NativeGameWindow? {
        guard supportsNativeGameWindow(for: item), let name = item.bottleName,
              let bottle = bottles.first(where: { $0.name == name }), let exe = programExecutable(for: item) else { return nil }
        _ = registryVersion
        let reg = bottle.url.appending(path: "user.reg")
        let modified = (try? reg.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let key = bottle.name + "|" + exe.lastPathComponent.lowercased()
        let configured: NativeGameWindow?
        if let written = nativeGameWindowWritten[key], written.at > modified {
            configured = written.mode
        } else if let hit = nativeGameWindowCache[key], hit.modified == modified {
            configured = hit.mode
        } else {
            configured = NativeGameWindow.configured(in: bottle, executable: exe)
            nativeGameWindowCache[key] = (modified, configured)
        }
        return configured ?? .standard
    }

    func setNativeGameWindow(_ mode: NativeGameWindow, for item: LibraryItem) {
        guard let name = item.bottleName, let bottle = bottles.first(where: { $0.name == name }),
              let engine = engine(for: bottle), engine.manifest.nativeGameWindow == true, !engine.manifest.isNativeARM64,
              let exe = programExecutable(for: item) else { return }
        let key = bottle.name + "|" + exe.lastPathComponent.lowercased()
        runBusy(L("Saving window mode")) {
            let changed = Date()
            try await mode.write(in: WineRunner(paths: self.paths, engine: engine, bottle: bottle), executable: exe)
            self.nativeGameWindowWritten[key] = (changed, mode)
            self.nativeGameWindowCache[key] = nil
            self.registryVersion += 1
        }
    }

    /// Whether the item's program needs Direct3D 12 (`ProgramNeeds.wantsDirect3D12`), remembered
    /// per executable and modification date: finding the executable walks the game's folder.
    private var direct3D12Cache: [String: (exe: URL, modified: Date, verdict: Bool)] = [:]
    func programNeedsDirect3D12(_ item: LibraryItem) -> Bool {
        guard let exe = programExecutable(for: item) else { return false }
        let modified = (try? exe.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        if let hit = direct3D12Cache[item.id], hit.exe == exe, hit.modified == modified { return hit.verdict }
        let verdict = ProgramNeeds.wantsDirect3D12(program: exe)
        direct3D12Cache[item.id] = (exe, modified, verdict)
        return verdict
    }

    /// The game's own icon as a PNG under covers/icons, read from its executable (the largest
    /// .exe in its folder, or a pin's own), or nil when there is none to read.
    func programIcon(for item: LibraryItem) -> URL? {
        guard let exe = programExecutable(for: item), let png = PEIcon.png(from: exe) else { return nil }
        let dir = paths.home.appending(path: "covers/icons", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: MacAppStub.bundleID(for: item.id) + ".png")
        guard (try? png.write(to: file, options: .atomic)) != nil else { return nil }
        return file
    }

    /// A Mac app for a launcher (Steam, Epic, …) that opens it, installing it first if needed
    /// (issue #53). Highball's own icon stands in for a cover.
    func makeMacApp(forLauncher id: String, short: String) {
        let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "png")
        writeMacApp(title: short, target: .launcher(id: id), cover: icon)
    }

    /// Trashes the Mac app for a game or a launcher (issue #97).
    func removeMacApp(libraryID: String) {
        guard let shortcut = shortcuts[libraryID], removingShortcuts.insert(shortcut.app).inserted else { return }
        shortcutQueue.async {
            do {
                let removed = try MacAppStub.remove(libraryID: shortcut.libraryID, at: shortcut.app)
                DispatchQueue.main.async {
                    self.shortcuts = self.shortcuts.filter { $0.value.app != shortcut.app }
                    self.removingShortcuts.remove(shortcut.app)
                    if removed { self.appendLog("removed shortcut at \(shortcut.app.path)") }
                    self.refreshShortcutIndex()
                }
            } catch {
                DispatchQueue.main.async {
                    self.removingShortcuts.remove(shortcut.app)
                    self.refreshShortcutIndex()
                    self.fail(error)
                }
            }
        }
    }

    /// Opens Wine's Add/Remove Programs in the environment, the way to uninstall a Windows
    /// program that was installed into it (issue #97). Nothing here is Highball's own data.
    /// A game the owner asked to remove, held until they confirm (highball#185).
    var pendingUninstall: (item: LibraryItem, route: Uninstall.Route)?

    /// Offers to remove a game. Nothing happens until the confirmation is answered, and nothing
    /// deletes files behind a store's back: Steam and the Epic tools do their own removing.
    func askUninstall(_ item: LibraryItem) {
        pendingUninstall = (item, Uninstall.route(for: item))
    }

    /// What is holding the progress strip when removing `item` needs it (Epic and GOG removals
    /// run there, one operation at a time), so the button can say why it waits. Nil otherwise.
    func uninstallWaitsFor(_ item: LibraryItem) -> String? {
        guard busy else { return nil }
        switch Uninstall.route(for: item) {
        case .epic, .gog: return busyTitle
        default: return nil
        }
    }

    /// Carries out the route the ask offered. `deleteSaves`: a GOG or Epic game's saves go with it.
    func uninstallConfirmed(deleteSaves: Bool = false) {
        guard let (item, route) = pendingUninstall else { return }
        pendingUninstall = nil
        guard let bottleName = item.bottleName, let bottle = bottles.first(where: { $0.name == bottleName }) else { return }
        // runBusy drops a second operation, so a removal confirmed while another one runs (the
        // ask opened just before it started) would do nothing at all: say so instead.
        if let holder = uninstallWaitsFor(item) {
            errorMessage = String(format: L("Highball is still busy with “%@”. Remove %@ once that has finished, or stop it in the bar at the bottom."), holder, item.title)
            return
        }
        switch route {
        case let .steam(appID):
            guard let engine = engine(for: bottle) else { return }
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            let url = Uninstall.steamURL(appID: appID)
            appendLog("\(item.title): asking Steam to uninstall it (\(url))")
            // Its dialog has to be seen, so the client gets the mode its window draws in.
            let mode = SteamRestart.windowRenderer(shortcut: nil, environment: bottle.settings.renderer,
                                                   dxmtRuns: Renderer.dxmt.availability(in: engine) == .available)
            Task.detached {
                // A running client takes the URL and shows its own dialog; with none running the
                // client starts first, which is what `start` does with a steam:// argument.
                if (try? await runner.forwardToRunningSteam([url])) == nil {
                    _ = try? await runner.start(SteamLibrary.steamExecutable(of: bottle), arguments: [url], renderer: mode)
                }
            }
        case let .epic(appName):
            epicUninstall(appName, title: item.title, in: bottle, deleteSaves: deleteSaves)
        case let .gog(id):
            gogUninstall(id: id, title: item.title, in: bottle, deleteSaves: deleteSaves)
        case .windowsUninstaller:
            openUninstaller(in: bottle)
        case .none:
            break
        }
    }

    func openUninstaller(in bottle: Bottle) {
        guard let engine = engine(for: bottle) else { return }
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        appendLog("\(bottle.name): opening Add/Remove Programs")
        Task.detached {
            _ = try? await runner.run(["uninstaller"], renderer: .wined3d, label: "uninstaller")
        }
    }

    /// Wine's Game Controllers panel (joy.cpl) for an environment: every joystick, gamepad, yoke or wheel Wine sees
    /// there, with a live test of its buttons and axes. A player whose game shows only mouse and keyboard can tell
    /// whether the device reaches Wine at all, where highball-db#574 took a diagnosis to learn that the arm64 engines
    /// before r6 started no controller bus.
    func openControllerTest(in bottle: Bottle) {
        guard let engine = engine(for: bottle) else { return }
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        appendLog("\(bottle.name): opening Game Controllers")
        Task.detached {
            _ = try? await runner.run(["control", "joy.cpl"], renderer: .wined3d, label: "joy.cpl")
        }
    }

    // MARK: Install funnel (UX plan 0.7)

    /// Local only. Nothing leaves the Mac unless the person reads the aggregate and sends it.
    func funnel(_ event: FunnelLog.Event, detail: String? = nil) {
        FunnelLog.append(.init(event: event, detail: detail), to: paths.logs)
    }
    /// The strip's one-time offer after the first game session of a minute or more.
    var funnelOffer = false
    private var funnelAsked: Bool {
        get { UserDefaults.standard.bool(forKey: "funnelAsked") }
        set { UserDefaults.standard.set(newValue, forKey: "funnelAsked") }
    }
    func declineFunnel() { funnelAsked = true; funnelOffer = false }
    /// Shows the aggregate as an issue draft in the browser; the person reads it there first.
    func sendFunnel() {
        funnelAsked = true; funnelOffer = false
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let text = FunnelLog.aggregate(FunnelLog.records(in: paths.logs), appVersion: version, macos: Machine.macOSVersion(), chip: machineChip)
        NSWorkspace.shared.open(FunnelLog.url(aggregate: text))
    }

    // MARK: Steam clients (UX plan §3.3, issue #33)

    /// Bottles with a Steam client running right now. A client left behind by a game launch is
    /// invisible otherwise, and a new steam.exe only forwards to it (#33); the strip shows it
    /// with Show and Quit.
    var steamClients: Set<String> = []
    @ObservationIgnored private var steamClientWatch: Task<Void, Never>?

    @ObservationIgnored private var discordWatch: Task<Void, Never>?
    @ObservationIgnored private var discordWatchID: UUID?
    @ObservationIgnored private var discordStopping: Task<Void, Never>?
    @ObservationIgnored private var discordEnvironments: [UUID: [String: String]] = [:]

    var discordSharingEnabled = UserDefaults.standard.bool(forKey: DiscordPresence.enabledDefaultsKey) {
        didSet {
            UserDefaults.standard.set(discordSharingEnabled, forKey: DiscordPresence.enabledDefaultsKey)
            DiscordPresence.shared.setEnabled(discordSharingEnabled)
            if discordSharingEnabled { startDiscordWatch() }
            else { stopDiscordWatch(); discordEnvironments.removeAll() }
        }
    }

    /// Discord's own apps, or any other client serving Discord's local socket (Vesktop with
    /// arRPC on), which is all the bridge needs.
    private var discordIsOpen: Bool {
        NSWorkspace.shared.runningApplications.contains {
            ["com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary"].contains($0.bundleIdentifier ?? "")
        } || DiscordPresence.shared.clientSocketPresent
    }

    private func stopDiscordWatch() {
        guard let watch = discordWatch else { return }
        watch.cancel()
        discordWatch = nil
        discordWatchID = nil
        discordStopping = Task.detached(priority: .utility) {
            // Close helpers now, even if the cancelled worker is awaiting a catalog response.
            DiscordPresence.shared.stop()
            await watch.value
        }
    }

    /// Only the session watcher asks for a game's environment, reusing its process list.
    private func discordEnvironmentPrefix(for session: GameSession) -> URL? {
        guard discordSharingEnabled, discordIsOpen, runningSessions.contains(session),
              discordEnvironments[session.id] == nil else { return nil }
        return bottles.first { $0.name == session.bottleName }?.url
    }

    private func rememberDiscordEnvironment(_ environment: [String: String], for session: GameSession) {
        guard discordSharingEnabled, discordIsOpen, runningSessions.contains(session) else { return }
        discordEnvironments[session.id] = environment
        startDiscordWatch()
    }

    private func startDiscordWatch() {
        guard discordSharingEnabled, !runningSessions.isEmpty, discordWatch == nil, discordIsOpen else { return }
        DiscordPresence.shared.setEnabled(true)
        let stopping = discordStopping
        let id = UUID()
        discordWatchID = id
        discordWatch = Task.detached(priority: .utility) { [weak self] in
            // Complete the previous shutdown before creating another helper after a quick toggle.
            await stopping?.value
            let presence = DiscordPresence.shared
            while !Task.isCancelled {
                guard let self else { break }
                let (sessions, bottles, engines, environments, paths, discordOpen) = await MainActor.run { [self] in
                    (self.runningSessions, self.bottles, self.engines, self.discordEnvironments, self.paths, self.discordIsOpen)
                }
                guard !Task.isCancelled, discordOpen, !sessions.isEmpty else { break }
                let activeBottles = bottles.filter { bottle in sessions.contains { $0.bottleName == bottle.name } }
                presence.retainBridges(for: activeBottles.map(\.url))
                for bottle in activeBottles {
                    guard !Task.isCancelled,
                          let session = sessions.first(where: { $0.bottleName == bottle.name && environments[$0.id] != nil }),
                          let env = environments[session.id],
                          let engine = engines.first(where: { $0.id == bottle.settings.engineID }) else { continue }
                    presence.ensureBridge(engine: engine, bottle: bottle, environment: env)
                }
                await presence.update(games: DiscordSessions.games(sessions), paths: paths)
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
            }
            presence.stop()
            await self?.discordWatchFinished(id)
        }
    }

    private func discordWatchFinished(_ id: UUID) {
        guard discordWatchID == id else { return }
        discordWatch = nil
        discordWatchID = nil
    }

    private func startSteamClientWatch() {
        guard steamClientWatch == nil else { return }
        steamClientWatch = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let bottles = await MainActor.run { [self] in self.bottles }
                let prefixes = WineRunner.runningSteamPrefixes(in: bottles.map(\.url))
                let running = Set(bottles.filter { prefixes.contains($0.url) }.map(\.name))
                await MainActor.run { [self] in if self.steamClients != running { self.steamClients = running } }
                // A first start that deadlocked after its bootstrap (issue #9) is restarted once.
                for bottle in bottles where running.contains(bottle.name) {
                    guard let root = SteamLibrary.steamRoot(of: bottle) else { continue }
                    if SteamFirstStart.isHung(steamRoot: root) {
                        await MainActor.run { [self] in self.restartHungFirstStart(bottle) }
                        continue
                    }
                    // The owned library fills in as the client loads it after sign-in (highball#199).
                    let signature = SteamOwnedLibrary.signature(steamRoot: root)
                    await MainActor.run { [self] in self.steamLibraryMayHaveChanged(bottle.name, signature: signature) }
                    // An install starting or finishing where the directory watcher can't hear it (highball#286).
                    let installs = SteamLibrary.installSignature(of: bottle)
                    await MainActor.run { [self] in self.steamInstallsMayHaveChanged(bottle.name, signature: installs) }
                    // Steam can park a launch on a dialog nobody sees (issue #74).
                    let waits = SteamGameAction.pending(steamRoot: root)
                    if !waits.isEmpty {
                        await MainActor.run { [self] in self.steamIsWaitingForAnAnswer(waits, in: bottle) }
                    }
                }
                try? await Task.sleep(for: .seconds(8))
            }
        }
    }

    /// Bottles whose stuck first start was already restarted this run: once is the deal, a
    /// second hang is something to report, not to loop on.
    @ObservationIgnored private var firstStartRestarted: Set<String> = []

    /// Steam's first start deadlocked after its bootstrap (issue #9): stop it and start it again,
    /// which is what fixes it; say so in the strip so the wait has a name.
    func restartHungFirstStart(_ bottle: Bottle) {
        guard !firstStartRestarted.contains(bottle.name), !busy else { return }
        firstStartRestarted.insert(bottle.name)
        appendLog("Steam's first start in \(bottle.name) got stuck after its update; restarting it once")
        stage = L("Steam's first start got stuck; restarting it")
        killBottle(bottle)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, let fresh = self.bottles.first(where: { $0.name == bottle.name }) else { return }
            self.showSteam(in: fresh)
        }
    }

    /// Waits already reported, so one dialog is mentioned once and not every 8 seconds. Each key
    /// carries the wait's own time (`Pending.key`), so the same game waiting again after Steam
    /// restarted, under the same ActionID, is mentioned again.
    @ObservationIgnored private var steamWaitsReported: Set<String> = []

    /// Steam stopped a launch and is waiting for the player to answer something in its own window
    /// — usually a publisher licence agreement (issue #74). Nothing is wrong with the game: the
    /// process starts and then sits there, every log is clean, and if the Steam window is behind
    /// another one the dialog is never seen. Say what is happening and put the window in front.
    /// `waits` come newest first, and the newest one not mentioned yet is mentioned, so a dialog
    /// still standing behind a newer one is mentioned at the next poll.
    func steamIsWaitingForAnAnswer(_ waits: [SteamGameAction.Pending], in bottle: Bottle) {
        func key(_ wait: SteamGameAction.Pending) -> String { "\(bottle.name)#\(wait.key)" }
        guard let waiting = waits.first(where: { !steamWaitsReported.contains(key($0)) }) else { return }
        steamWaitsReported.insert(key(waiting))
        let name = SteamLibrary.games(in: bottle).first { $0.appid == waiting.appID }?.name
        let message = SteamGameAction.message(for: waiting, name: name)
        appendLog(message)
        stage = message
        showSteam(in: bottle)
    }

    /// Brings the bottle's Steam window forward (the running client is asked to show it; with
    /// none running this is a normal Steam start).
    func showSteam(in bottle: Bottle) {
        let steam = SteamLibrary.steamExecutable(of: bottle)
        launch(pin: Pin(name: "Steam", path: Pin.storagePath(for: steam, driveC: bottle.driveC)), in: bottle)
    }

    /// Whether a game the app knows about runs in the bottle: Quit on the Steam row hides then.
    func sessionRuns(in bottle: Bottle) -> Bool { runningSessions.contains { $0.bottleName == bottle.name } }

    // MARK: Sessions (UX plan 0.6)

    /// Games running right now, from their processes. The library shows them and offers Stop;
    /// nothing here blocks the app while a game runs. Kept in the home as well (RunningGames), so
    /// `highball play --wait` returns when its game quits (highball#432).
    var runningSessions: [GameSession] = [] {
        didSet { writeRunningGames() }
    }
    /// Steam for Mac games started from Highball and running now, by library id, seen by their
    /// process (watchMacSteamGame). Steam for Mac starts them, so there is no process of ours.
    var macSteamRunning: Set<String> = [] {
        didSet { writeRunningGames() }
    }
    /// Steam for Mac games Highball asked Steam to start whose process has not appeared yet.
    var macSteamStarting: Set<String> = []

    /// A Mac build Highball started, for the strip: starting (a Steam for Mac game Steam has not
    /// started yet) or running, with a Quit for the running one. Windows builds have their
    /// sessions; Mac builds had nothing on screen (highball#432).
    struct MacRun: Identifiable, Equatable {
        let id: String
        let title: String
        let started: Date?
        let starting: Bool
    }
    var macRuns: [MacRun] {
        let running = Set(macGameProcesses.keys).union(macSteamRunning)
        return running.union(macSteamStarting).sorted().compactMap { id in
            guard let item = libraryItems.first(where: { $0.id == id }) else { return nil }
            return MacRun(id: id, title: displayTitle(item), started: macLaunchedAt[id], starting: !running.contains(id))
        }
    }

    /// Asks a running Mac build to quit as Command Q would: every app from its folder, and the
    /// process Highball started. A game may ask to save first, which is its own business. A
    /// process that is not an app gets a terminate instead.
    func quitMacGame(_ run: MacRun) {
        guard let item = libraryItems.first(where: { $0.id == run.id }) else { return }
        let started = macGameProcesses[run.id].flatMap { $0.isRunning ? $0 : nil }
        let folder = macFolder(for: item)
        appendLog("\(run.title): asking the Mac version to quit")
        Task { [weak self] in
            var pids = Set(await Task.detached { folder.map(MacGameWatch.processes(runningFrom:)) ?? [] }.value)
            if let started { pids.insert(started.processIdentifier) }
            let apps = pids.compactMap(NSRunningApplication.init(processIdentifier:)).filter { $0.activationPolicy == .regular }
            for app in apps { app.terminate() }
            if apps.isEmpty, let started { started.terminate() }
            if apps.isEmpty, started == nil { self?.appendLog("\(run.title): no app of its Mac version was found running") }
        }
    }
    @ObservationIgnored private var runningGamesWritten: Set<String>?
    /// What RunningGames holds for `highball play --wait`: the sessions in environments, the Mac
    /// builds Highball started (Epic and GOG ones by their process, Steam for Mac ones by watching).
    /// Before, only sessions counted, so a wait on a Mac game ended at --start-timeout
    /// (highball#432, Terraforming Mars through Steam for Mac).
    private func writeRunningGames() {
        let ids = Set(runningSessions.compactMap(\.libraryID)).union(macGameProcesses.keys).union(macSteamRunning)
        guard ids != runningGamesWritten else { return }
        runningGamesWritten = ids
        RunningGames.write(ids.sorted(), paths: paths)
    }
    /// The last session that ended, for the post-play prompt to come.
    var lastEndedSession: SessionRecord?
    /// A finished session worth asking about: at least a minute of play (a shorter one is a
    /// crash, and the early-exit alert already covers that). The strip asks once; Not now clears it.
    var postPlay: SessionRecord?

    /// Opens highball-db's report form prefilled from the session. The rating is theirs to give.
    func reportPlay(_ record: SessionRecord) {
        let bottle = bottles.first { $0.name == record.bottle }
        let engine = bottle?.settings.engineID ?? "?"
        // A game with no mode of its own ran on the environment's mode, so the report says that
        // one: two of three app-sent reports on 2026-09-13 arrived with the mode empty.
        let renderer = record.renderer ?? bottle?.settings.renderer.rawValue
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        // The environment's settings go along (highball#159): a pinned program adds its own.
        let pin = bottle?.settings.pins.first { $0.name == record.title }
        let settings = bottle.map { PlayReport.settingsSummary($0.settings, pin: pin) }
        NSWorkspace.shared.open(PlayReport.url(title: record.title, appid: record.appid, renderer: renderer,
                                               chip: Machine.chip(), macos: Machine.macOSVersion(), engine: engine,
                                               minutes: record.seconds / 60, version: version, settings: settings))
        postPlay = nil
    }

    /// The newest launch log for a game, by the log's name. A Steam game runs inside the client,
    /// whose log carries its output; a program's log carries the program's name.
    func lastLaunchLog(for item: LibraryItem) -> URL? {
        guard let bottleName = item.bottleName else { return nil }
        let executable: String
        switch item.source {
        case .steam: executable = "steam.exe"
        case .pin:
            guard let pin = bottles.first(where: { $0.name == bottleName })?.settings.pins.first(where: { $0.id == item.pinID }) else { return nil }
            executable = URL(fileURLWithPath: pin.path.replacingOccurrences(of: "\\", with: "/")).lastPathComponent
        case .battlenet:
            // The game runs under Battle.net, so its log is that of the launcher Play started.
            guard let game = battleNetGame(for: item, in: bottleName),
                  let start = BattleNetLibrary.launch(game, client: bottles.first(where: { $0.name == bottleName }).flatMap(BattleNetLibrary.client(in:))) else { return nil }
            executable = start.executable.lastPathComponent
        default: return nil
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.logs.path)) ?? []
        // A Steam game's lines are in the log of the client that ran it, not in the empty one a
        // later "open Steam" handed over to that client (LaunchLogs.newestWithOutput).
        let name = item.source == .steam
            ? LaunchLogs.newestWithOutput(names: names, bottle: bottleName, executable: executable) { LaunchLogs.hasOutput(paths.logs.appending(path: $0)) }
            : LaunchLogs.newest(names: names, bottle: bottleName, executable: executable)
        return name.map { paths.logs.appending(path: $0) }
    }
    private var sessionWatchers: [UUID: Task<Void, Never>] = [:]

    func session(forAppID appid: Int) -> GameSession? { runningSessions.first { $0.appid == appid } }

    private func beginSession(_ session: GameSession, processList: String, processFacts: [ProcessFacts] = []) {
        // A game whose install folder is known is also followed by its environment's processes,
        // working directory included, so one its launcher started and left, or one started again
        // by its bare file name, keeps its session (highball#879, GameWatch, SessionWatch.isGameProcess).
        let environment = bottles.first { $0.name == session.bottleName }?.url
        runningSessions.append(session)
        appendLog("\(session.title) is running")
        bringForwardWhenItDraws(session)
        moveToChosenDisplay(session)
        if !FunnelLog.records(in: paths.logs).contains(where: { $0.event == .firstGameProcess }) { funnel(.firstGameProcess) }
        sessionWatchers[session.id] = Task.detached { [weak self] in
            // The game's program names, learned while its folder shows on the command line, so a
            // relaunch that carries only the file name still counts (SessionWatch.programNames).
            var watch = GameWatch(session, prefix: environment)
            let first = SessionWatch.Sighting(ps: processList, processes: processFacts)
            watch.learn(from: first)
            if let prefix = await self?.discordEnvironmentPrefix(for: session),
               let env = DiscordSessions.environment(for: session, prefix: prefix, seen: first, names: watch.names) {
                await self?.rememberDiscordEnvironment(env, for: session)
            }
            // A game that is gone for two consecutive checks has ended; one miss can be a
            // process table read racing a restart (some games relaunch themselves once).
            // Detached: the `ps` behind isAlive must never run on the main thread.
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                let seen = watch.look()
                if watch.sees(seen) {
                    misses = 0
                    if let prefix = await self?.discordEnvironmentPrefix(for: session),
                       let env = DiscordSessions.environment(for: session, prefix: prefix, seen: seen, names: watch.names) {
                        await self?.rememberDiscordEnvironment(env, for: session)
                    }
                    await self?.startDiscordWatch()
                    continue
                }
                misses += 1
                if misses >= 2 { break }
            }
            await MainActor.run { self?.endSession(session, reason: "ended") }
        }
        startDiscordWatch()
    }

    /// Since macOS 14 an app comes forward only when the app in front lets it, and a game Highball
    /// started could open its first window behind Highball's: a key prompt the player never saw
    /// (highball#286). While Highball is still the app in front, it hands over to the game's
    /// process as soon as that process has a window on screen, checking every two seconds for
    /// two minutes. Once the player has gone to another app, Highball is no longer in front and
    /// the game waits its turn, as any app would.
    private func bringForwardWhenItDraws(_ session: GameSession) {
        guard let prefix = bottles.first(where: { $0.name == session.bottleName })?.url else { return }
        Task { @MainActor [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.runningSessions.contains(session), NSApp.isActive else { return }
                let pids = await Task.detached { SessionWatch.pids(ofPrefix: prefix, session: session) }.value
                guard let pid = pids.first(where: Self.hasWindowOnScreen),
                      let game = NSRunningApplication(processIdentifier: pid) else { continue }
                let done = game.activate(from: .current, options: [])
                self.appendLog(done ? "brought \(session.title) to the front" : "macOS kept \(session.title) behind")
                return
            }
        }
    }

    /// Moves the game's windows onto the display the player chose on its page (Accessibility API;
    /// Wine's Mac driver always opens on the main display). Checks once a second for two minutes,
    /// moving each window once so one the player drags afterwards stays put.
    private func moveToChosenDisplay(_ session: GameSession) {
        guard let id = session.libraryID, let uuid = libraryDisplays[id],
              let prefix = bottles.first(where: { $0.name == session.bottleName })?.url else { return }
        guard WindowMover.ensureTrusted(prompt: false) else {
            appendLog("\(session.title): moving to a display needs Accessibility permission for Highball (System Settings > Privacy & Security > Accessibility)")
            return
        }
        // Off the main actor: AX calls can block while the game loads. Only the checks hop back.
        Task.detached { [weak self] in
            var handled: [AXUIElement] = []
            for _ in 0..<120 {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                let state = await MainActor.run { () -> (running: Bool, monitor: Monitor?) in
                    (self.runningSessions.contains(session), Monitor.connected().first(where: { $0.id == uuid }))
                }
                guard state.running else { return }
                guard let monitor = state.monitor else {
                    await self.appendLog("\(session.title): chosen display is not connected, leaving the window where it opened")
                    return
                }
                for pid in SessionWatch.pids(ofPrefix: prefix, session: session) {
                    for _ in 0..<WindowMover.move(pid: pid, to: monitor.bounds, alreadyMoved: &handled) {
                        await self.appendLog("moved \(session.title) to \(monitor.name)")
                    }
                }
            }
        }
    }

    /// Whether the process owns a normal window on screen. Owner and layer come without the
    /// screen recording permission, which only window titles need.
    private static func hasWindowOnScreen(_ pid: pid_t) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return windows.contains { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
    }

    /// Work a launch leaves for the end of its session (a GOG game's comet and save upload).
    @ObservationIgnored private var sessionEndActions: [UUID: (SessionRecord) -> Void] = [:]

    /// An Epic game's save upload, for the end of its session: apart from sessionEndActions, which
    /// gogStartComet reads as GOG sessions with a comet.
    @ObservationIgnored private var epicSessionEnds: [UUID: () -> Void] = [:]

    private func endSession(_ session: GameSession, reason: String) {
        guard runningSessions.contains(session) else { return }
        runningSessions.removeAll { $0.id == session.id }
        defer {
            if let action = sessionEndActions.removeValue(forKey: session.id), let record = lastEndedSession { action(record) }
            epicSessionEnds.removeValue(forKey: session.id)?()
        }
        discordEnvironments[session.id] = nil
        if runningSessions.isEmpty { stopDiscordWatch() }
        sessionWatchers[session.id]?.cancel()
        sessionWatchers[session.id] = nil
        let record = SessionRecord(title: session.title, bottle: session.bottleName, appid: session.appid,
                                   started: session.started, ended: Date(), reason: reason, renderer: session.renderer)
        SessionWatch.append(record, to: paths.logs)
        lastEndedSession = record
        funnel(.sessionEnded, detail: "\(record.seconds) s, \(reason)")
        if record.seconds >= 60 {
            postPlay = record
            // The consent question comes after the first game that ran for a minute, never
            // before (0.7); asked once, whatever the answer.
            if !funnelAsked { funnelOffer = true }
        }
        appendLog("\(session.title) \(reason) after \(record.seconds / 60) min")
    }

    /// Ends the game's own processes and leaves Steam and the server running, so the next
    /// Play needs no cold start.
    func stopSession(_ session: GameSession) {
        guard let bottle = bottles.first(where: { $0.name == session.bottleName }) else {
            // The environment was deleted while the game "ran": end the record, no ghost prompt.
            endSession(session, reason: "stopped"); postPlay = nil; return
        }
        let prefix = bottle.url
        // terminate waits out a grace period: off the main thread, then the record.
        Task.detached {
            _ = ProcessTable.terminate(SessionWatch.pids(ofPrefix: prefix, session: session))
            await MainActor.run { self.endSession(session, reason: "stopped") }
        }
    }

    /// Ends a bottle's Steam client from the strip's Quit, off the main thread (a stop waits
    /// on the wineserver for up to ten seconds).
    func quitSteam(in bottle: Bottle) {
        guard let engine = engine(for: bottle) else { return }
        let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
        // A game may be running under Steam even when Highball did not start it (launched from
        // Steam's own window); killing the wineserver would take it down. Refuse then.
        guard !runner.steamGameIsRunning() else {
            fail(HighballError.failed(L("A game is still running in this environment. Quit it first, then quit Steam.")))
            return
        }
        steamClients.remove(bottle.name)
        Task.detached { try? runner.kill() }
    }

    func launch(pin: Pin, in bottle: Bottle) {
        // A program its GOG tile stands for plays as that game, with comet and cloud saves,
        // wherever it was started from (the environment's Programs list, a tile from before).
        // It runs the program and arguments the player picked, whatever the GOG tile plays.
        if let standing = gogItem(standingFor: pin, in: bottle) {
            let (item, covered) = standing
            appendLog("\(pin.name): playing it as \(item.title) from GOG, for achievements and cloud saves")
            let mode = bottle.settings.launchRenderer(for: gameDB.entry(for: item), requested: pin.renderer,
                                                      gameOverride: rendererOverride(for: item))
            gogPlay(item, in: bottle, renderer: mode, as: covered)
            return
        }
        guard let engine = engine(for: bottle) else { return }
        // The Programs list can start the pin directly, without going through Play.
        let item = libraryItems.first { $0.pinID == pin.id }
        let entry = item.flatMap { gameDB.entry(for: $0) }
        let mode = bottle.settings.programMode(for: entry, own: pin.renderer, gameOverride: item.flatMap { rendererOverride(for: $0) })
        let pin = pin.launching(with: mode.renderer)
        // A pinned program's own mode behind an unaccepted licence gets the same ask as a game's
        // (#61); the runner degrades any other mode the engine lacks, with a note.
        if let wanted = pin.renderer ?? Optional(bottle.settings.renderer),
           case .needsLicence = wanted.availability(in: engine),
           let item {
            pendingD3DMetal = D3DMetalAsk(item: item, engine: engine, reason: mode.reason,
                                          programNeedsDirect3D12: { self.programNeedsDirect3D12(item) })
            return
        }
        guard !launchingPins.contains(pin.id) else {
            fail(HighballError.failed(String(format: L("%@ is already starting or running. If its window never appeared, stop the environment's processes in Settings, then try again."), String(describing: pin.name))))
            return
        }
        // runBusy refuses a second operation silently; the pin must not be marked as launching then.
        guard !busy else { return }
        launchingPins.insert(pin.id)
        // Steam's very first launch bootstraps its client for 15–25 minutes and looks frozen the
        // whole time (#31, #9). Detect it (no CEF dir yet) and show the progress sheet with honest
        // expectations instead of launching silently into what reads as a hang.
        let cef = SteamLibrary.steamFolder(of: bottle).appending(path: "bin/cef")
        let steamFirstBoot = isSteamUI(pin) && !FileManager.default.fileExists(atPath: cef.path)
        // The database game the library matches this program to keeps its fix's variables, as its
        // page says, with the program's own winning (highball#486). A program with no row of its
        // own that sits in the folder of a library game in this environment (the game's launcher,
        // or its exe started with Run a Windows program) gets that game's variables the same way;
        // its mode stays its own (highball#371).
        let gameID = LibraryIndex.gameForVariables(ownRow: entry?.id, program: pin.executableURL(driveC: bottle.driveC)) {
            gameFolders(in: bottle)
        }
        let gameEnvironment = pin.environment(withGame: bottle.settings.environment(forGame: gameID))
        runBusy(steamFirstBoot ? L("Starting Steam for the first time — it downloads and unpacks its own client") : String(format: L("Starting %@"), pin.name),
                expected: steamFirstBoot ? L("usually 15–25 minutes; long quiet stretches are normal") : nil,
                done: .handedOff,
                stop: .killBottle(bottle, label: L("Stop")),
                cleanup: { [weak self] in self?.launchingPins.remove(pin.id) }) { [self] in
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            var extraEnvironment = gameEnvironment
            // A Steam client left running by a game launch answers a new steam.exe by swallowing
            // it (issue #33). Ask it to show its window instead, and leave the wineserver alone:
            // a game may still be running under it.
            await BottleStore.preflight(runner: runner, bottle: bottle) { line in Task { @MainActor in self.appendLog(line) } }
            // A client a game's Play started under D3DMetal shows a black window; with no game
            // running it is restarted so the window gets the mode it draws with (highball#416, #565).
            let window = SteamRestart.windowMode(shortcut: pin.renderer, environment: bottle.settings.renderer,
                                                 dxmtRuns: Renderer.dxmt.availability(in: engine) == .available)
            if isSteamUI(pin),
               let live = runner.runningSteamEnvironment(), SteamRestart.windowNeedsRestart(live: live, window: window),
               !runner.steamGameIsRunning() {
                await MainActor.run { self.appendLog("Steam was running with D3DMetal, which leaves its window black, so it restarts with \(Renderer.displayName(window))") }
                try await runner.stopSteam()
            }
            if isSteamUI(pin), let shown = try await runner.showRunningSteam(onOutput: { line in Task { @MainActor in self.appendLog(line) } }) {
                await MainActor.run { self.appendLog("Steam was already running; asked it to show its window") }
                if shown.crashedEarly { /* the forward exits at once by design; not a crash */ }
                return
            }
            // The stop that gives Steam's window sync off would end any program running here, so
            // a busy environment keeps its server and Steam joins it (highball#862).
            if isSteamUI(pin), bottle.settings.sync != SyncMode.none {
                // A stop still under way (Quit Steam, a display mode change) would leave a dying
                // program and its server in view, so the look waits for it as start() does.
                await PrefixStops.waitUntilStopped(bottle.url)
                let idle = runner.isIdleApartFromSteamClient()
                let serverRuns = idle || ProcessTable.liveServer(forPrefix: bottle.url) != nil
                let liveSync = idle || !serverRuns ? nil : ProcessTable.liveServerSync(forPrefix: bottle.url)
                switch SteamRestart.windowStart(sync: bottle.settings.sync, idle: idle, serverRuns: serverRuns, liveSync: liveSync) {
                case .syncOff(let stop):
                    if stop {
                        try? runner.kill()                  // restart the wineserver so sync=none takes effect
                        try? await Task.sleep(for: .seconds(2))
                    }
                    extraEnvironment = ["WINEMSYNC": "0", "WINEESYNC": "0"]
                case .joinsRunningProgram:
                    let mode = liveSync.map { " (\($0.rawValue))" } ?? ""
                    await MainActor.run { self.appendLog("Steam's window starts with the environment's sync\(mode) because a program is running there. It may hang until that program quits and Steam is opened again") }
                case .asIs:
                    break
                }
            }
            let extra = extraEnvironment
            var started = pin
            if isSteamUI(pin), let mode = SteamRestart.windowRenderer(shortcut: pin.renderer, environment: bottle.settings.renderer,
                                                                      dxmtRuns: Renderer.dxmt.availability(in: engine) == .available) {
                started.renderer = mode
                await MainActor.run { self.appendLog("Steam's window opens with \(Renderer.displayName(mode)), since it stays black with D3DMetal. Games still start with D3DMetal.") }
            }
            let steamPin = started
            // The process outlives "starting": busy covers the start only, then the Steam row
            // (a client) or a session (anything else) carries it, and the app stays free (0.6).
            let box = LaunchOutcome()
            let log = logLine(box)
            let steamUI = isSteamUI(pin)
            watchedLaunch(box) {
                if steamUI {
                    let (r, resumed) = try await runner.startResumingKnownSteamCrash(pin: steamPin, extraEnvironment: extra) { line in
                        log(line)
                        if line.contains("relaunching so it resumes") {
                            Task { @MainActor in self.stage = L("Steam crashed at a known spot — relaunching to resume the update") }
                        }
                    }
                    if resumed { await MainActor.run { self.appendLog("resumed after the known crash") } }
                    return r
                }
                return try await runner.start(pin: pin, extraEnvironment: extra, onOutput: log)
            }
            let markers = SessionWatch.markers(executable: pin.executableURL(driveC: bottle.driveC))
            let prefix = bottle.url
            let handedOff = try await awaitHandoff(box, program: pin.name, timeout: steamUI ? nil : 360) {
                if steamUI {
                    // A first boot is "started" once the client is unpacked and running; the
                    // Steam row shows it from then on.
                    guard FileManager.default.fileExists(atPath: cef.path) else { return false }
                    return await Task.detached { WineRunner.steamIsRunning(inPrefix: prefix) }.value
                }
                let processes = await Self.processList()
                box.processList = processes
                return SessionWatch.isAlive(markers: markers, ps: processes)
            } crashed: { result in
                // A program whose file is not a Windows executable never ran: Wine's loader hands
                // it to start.exe, which reports "File not found" within seconds. Another graphics
                // mode cannot help, so say what is wrong instead of proposing one (highball#245).
                guard PEExportName.isWindowsExecutable(at: pin.executableURL(driveC: bottle.driveC)) else {
                    self.appendLog(String(format: L("%@ did not start: its file is not a Windows program (empty or cut short), so Wine could not run it. Install it again; for Steam, the Steam row offers the installer."), String(describing: pin.name)))
                    return
                }
                let current = pin.renderer ?? bottle.settings.renderer
                self.crashSuggestion = CrashSuggestion(program: pin.name, bottleName: bottle.name,
                                                       renderer: Renderer.suggestion(after: current, d3dmetalAvailable: engine.rendererDir("d3dmetal") != nil, vkd3dAvailable: engine.rendererDir("vkd3d") != nil),
                                                       logPath: result.log.path, current: current, seconds: Int(result.duration),
                                                       alternateEngine: self.alternateEngine(for: bottle))
            }
            guard handedOff else { return }
            if steamUI {
                steamClients.insert(bottle.name)   // the poll would take up to 8 s to notice
            } else {
                beginSession(GameSession(title: pin.name, bottleName: bottle.name, appid: nil, markers: markers,
                                         renderer: (pin.renderer ?? bottle.settings.renderer).rawValue,
                                         libraryID: "pin:\(bottle.name):\(pin.id.uuidString)"), processList: box.processList)
            }
        }
    }

    func update(_ bottle: Bottle) {
        do { try bottleStore.update(bottle); refresh() } catch { fail(error, bottle: bottle) }
    }

    /// Discussion #157: the environment's Documents becomes a real folder inside it (or the link
    /// to the Mac's Documents again). The prefix changes first, the setting records it; a failure
    /// leaves the setting as it was, so the switch never claims a shape the prefix does not have.
    func setKeepFilesInside(_ on: Bool, for bottle: Bottle) {
        var copy = bottles.first { $0.name == bottle.name } ?? bottle
        guard copy.settings.keepFilesInside != on else { return }
        do {
            for line in try UserFolders.set(inside: on, driveC: copy.driveC) { appendLog(line) }
            copy.settings.keepFilesInside = on
            update(copy)
        } catch { fail(error, bottle: copy) }
    }

    /// Engines Settings offers to remove: not the default, and no environment's engine.
    var removableEngines: [InstalledEngine] {
        EngineStore.removableEngines(installed: engines, referencedIDs: Set(bottles.map(\.settings.engineID)),
                                     defaultID: defaultEngine?.id)
    }

    /// Removes an engine no environment uses, after the owner confirmed it in Settings. The
    /// environments are read again from disk first, so one moved onto the engine since the list
    /// was drawn keeps it.
    func removeEngine(_ id: String) {
        guard let engine = removableEngines.first(where: { $0.id == id }) else { return }
        runBusy(String(format: L("Removing engine %@"), id)) { [self] in
            let referenced = Set(try bottleStore.list().map(\.settings.engineID))
            guard !referenced.contains(id) else {
                throw HighballError.failed(String(format: L("Engine %@ is used by an environment again, so it stays."), String(describing: id)))
            }
            let root = engine.root
            try await Task.detached { try FileManager.default.removeItem(at: root) }.value
            await MainActor.run { self.appendLog("engine \(id) removed from Settings (no environment used it)"); self.refresh() }
        }
    }

    /// Deletes an environment. With `keepSaves` its save folders are copied into Highball's
    /// save backups first, and a copy that fails stops the delete.
    func deleteBottle(_ name: String, keepSaves: Bool) {
        // The row and its Delete item stay on screen for the whole operation, so without this a
        // second click started a second delete and the loser reported "missing" for a delete that
        // was in fact succeeding.
        guard !deletingBottles.contains(name) else { return }
        deletingBottles.insert(name)
        runBusy(String(format: L("Deleting the %@ environment"), name), showLogSheet: false,
                cleanup: { [weak self] in self?.deletingBottles.remove(name) }) { [self] in
            let store = bottleStore
            let killer = killerFor(name)
            let environment = paths.bottle(name), backups = paths.saveBackups
            // Stop the bottle before anything moves: `wineserver -k` resolves the prefix by path,
            // so after the rename it exits 1 and leaves the server running. It is a synchronous
            // wineserver call that measured 2.3 s against a live server, so it belongs off the
            // main actor with the purge rather than in front of it, freezing the window.
            // A prefix can be tens of GB, and the old delete ran the whole walk on the main
            // actor — 985 ms for 20,841 entries, minutes for a big Steam bottle.
            // The saves are copied after the stop, so nothing is still writing them.
            let (kept, leftovers) = try await Task.detached {
                killer?()
                let kept = keepSaves ? try EnvironmentSaves.keep(environment: environment, name: name, backups: backups) : nil
                return (kept, try store.delete(name))
            }.value
            await MainActor.run {
                if keepSaves {
                    self.appendLog(kept.map { "kept the saves of '\(name)' in \($0.folder.path) (\(ByteCountFormatter.string(fromByteCount: $0.bytes, countStyle: .file)))" }
                                   ?? "'\(name)' held no saves to keep")
                }
                if self.selectedBottle == name { self.selectedBottle = nil }
                guard let first = leftovers.first else { return }
                self.errorIsPartialSuccess = true
                self.errorMessage = """
                    '\(name)' is deleted and the name is free again. Some of its files are still \
                    on disk because macOS refused to remove them, starting at \(first.path) \
                    (\(first.reason)). Highball keeps them in .trash inside its data folder and \
                    tries again each time it starts.
                    """
            }
        }
    }

    /// Builds the stop-the-bottle work on the main actor (where the state lives) but hands it
    /// back as a closure, so the blocking `wineserver -k` runs wherever the caller wants it.
    private func killerFor(_ name: String) -> (@Sendable () -> Void)? {
        // A damaged bottle is not in `bottles`, and it is exactly the one whose wineserver most
        // needs stopping: nothing else has been able to touch it.
        let bottle = bottles.first { $0.name == name }
            ?? Bottle(url: paths.bottle(name),
                      settings: BottleSettings(name: name, engineID: engines.first?.id ?? ""))
        guard let engine = engine(for: bottle) else { return nil }
        let paths = paths
        return { try? WineRunner(paths: paths, engine: engine, bottle: bottle).kill() }
    }

    func removePin(_ pin: Pin, from bottle: Bottle) {
        var copy = bottle
        copy.settings.pins.removeAll { $0.id == pin.id }
        update(copy)
    }

    /// Replace a pin wholesale (program settings sheet: arguments, environment, renderer).
    func updatePin(_ pin: Pin, in bottle: Bottle) {
        var copy = bottle
        if let i = copy.settings.pins.firstIndex(where: { $0.id == pin.id }) {
            copy.settings.pins[i] = pin
            update(copy)
        }
    }

    func setPinRenderer(_ renderer: Renderer?, pin: Pin, in bottle: Bottle) {
        var copy = bottle
        if let i = copy.settings.pins.firstIndex(where: { $0.id == pin.id }) {
            copy.settings.pins[i].renderer = renderer
            update(copy)
        }
    }

    /// A game folder on a drive that keeps Mac metadata in `._` files beside each file (exFAT, FAT,
    /// some network shares) shows the game those files as its own: Alice: Madness Returns failed on
    /// the 4,407 in a Steam library on an exFAT drive, and a reinstall brought them back
    /// (highball-db#429). The ones beside the game's files go before each launch, off the main
    /// thread; a folder on APFS is not walked.
    private func removeMacMetadataFiles(from folder: URL?, of title: String) async {
        guard let folder else { return }
        let removed = await Task.detached { AppleDouble.cleanGameFolder(folder) }.value
        guard removed > 0 else { return }
        appendLog("Removed \(removed) macOS '._' files from \(title)'s folder. Its drive keeps Mac metadata in them, and the game would read them as files of its own.")
    }

    /// Launch a Steam game by appid through the bottle's Steam client.
    func launchGame(_ game: SteamGame, in bottle: Bottle, renderer preferred: Renderer? = nil) {
        guard let engine = engine(for: bottle) else { return }
        if let running = session(forAppID: game.appid) {
            fail(HighballError.failed(String(format: L("%@ is already running."), String(describing: running.title))))
            return
        }
        let steam = SteamLibrary.steamExecutable(of: bottle)
        let entry = gameDB[game.appid]
        // A mode the user set on the environment is respected, as the page promises; the row's
        // verified mode applies otherwise, and a forced mode (the D3DMetal ask) beats both. The
        // same rule as every other store's launch (PlayMode), with the row found by app id.
        let renderer = bottle.settings.runnerRenderer(request: preferred, row: entry?.effectiveRenderer())
        // Per-game launch args ride the db (e.g. windowed for legacy CS:GO on macOS 26, #21), then
        // the ones the player set on the game's page (highball#236).
        let extraArgs = (entry?.effectiveLaunchArgs() ?? []) + (libraryLaunchArgs["steam:\(game.appid)"] ?? [])
        // The variables this game's recipe scoped to it (highball#198); other games get none of them.
        let gameEnvironment = bottle.settings.environment(forGame: entry?.id)
        let markers = SessionWatch.markers(installdir: game.installdir)
        let folder = game.installdir.isEmpty ? nil : game.installFolder
            ?? SteamLibrary.steamFolder(of: bottle).appending(path: "steamapps/common/\(game.installdir)", directoryHint: .isDirectory)
        // The busy sheet covers the start only: Steam's client outlives the game and its launch
        // call says nothing about it, so the game's own processes decide when "starting" ends
        // and a session begins, and the app is free while the game runs (UX plan 0.6).
        runBusy(String(format: L("Starting %@"), game.name), expected: L("a cold Steam client can take a couple of minutes"),
                done: .handedOff,
                stop: .killBottle(bottle, label: L("Stop"))) { [self] in
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            await adoptRuntimesInstalledByGames(in: bottle, engine: engine)
            await removeMacMetadataFiles(from: folder, of: game.name)
            do { try await SteamGameIdentity.shared.prepare(game, in: bottle, engine: engine) }
            catch { await MainActor.run { self.appendLog("Could not prepare the macOS identity for \(game.name): \(error.localizedDescription)") } }
            // A running client would serve the launch with its own environment; when that is
            // not the game's, cold-start first: never under a running game, Steam's or not.
            // A kept client is said out loud, in the activity log and in the launch log's header:
            // the game runs on the client's stack, and a report must not claim otherwise.
            var headerNote: String?
            var served = renderer ?? bottle.settings.renderer
            switch try await runner.restartSteamIfMismatched(renderer: renderer, extraEnvironment: gameEnvironment, mayRestart: !sessionRuns(in: bottle)) {
            case .restarted(let why):
                await MainActor.run { self.appendLog("Restarting Steam before \(game.name): \(why).") }
            case .kept(let why, let live):
                let liveName = Renderer(rawValue: live).map(Renderer.displayName) ?? live
                let text = "Steam keeps running as it is because a game is still open in \(bottle.name): \(why). \(game.name) gets the client's \(liveName) stack, not \(Renderer.displayName(served)). Quit the open game or crash window, or press Stop all processes, then Play again."
                headerNote = text
                if let r = Renderer(rawValue: live) { served = r }
                await MainActor.run { self.appendLog(text) }
            case .noClient, .serves:
                break
            }
            // A client on the D3DMetal stack cannot draw Steam's pre-launch notices ("controller
            // recommended", the Steam Input question a PlayStation controller brings), so a launch
            // would wait on one for good. No client runs at this point when the launch cold-starts
            // one, which is when the record can be written (see SteamLaunchNotice).
            if served == .d3dmetal, runner.runningSteamEnvironment() == nil {
                let root = SteamLibrary.steamFolder(of: bottle)
                if SteamLaunchNotice.markSeen(steamRoot: root, appID: game.appid) > 0 {
                    await MainActor.run { self.appendLog("Recorded Steam's pre-launch notices for \(game.name) as seen: Steam cannot show them in D3DMetal mode.") }
                }
            }
            let note = headerNote, servedRenderer = served
            // The game counts by its command line or by working in its folder: Synergia Demo's
            // Ren'Py launcher starts the game with doubled backslashes and exits (highball#879).
            let folders = await Task.detached { SessionWatch.folders(folder) }.value
            let watch = GameWatch(rule: GameProcessRule(markers: markers, folders: folders), prefix: bottle.url)
            // What the wait looks for, in Details: a launch that never saw a running game left
            // nothing to tell which folder name it watched (highball#629, a demo whose folder is
            // named in Chinese, which ps printed as escapes until 0.10.31, SessionWatchSteamFolderTests).
            await MainActor.run {
                self.appendLog(game.installdir.isEmpty
                    ? "\(game.name): Steam's record of it names no install folder, so its process can't be recognized"
                    : "\(game.name): waiting for a process running from steamapps/common/\(game.installdir)")
            }
            let box = LaunchOutcome()
            let log = logLine(box)
            watchedLaunch(box) {
                try await runner.start(steam, arguments: ["-silent", "-applaunch", String(game.appid)] + extraArgs, renderer: renderer, extraEnvironment: gameEnvironment, headerNote: note, onOutput: log)
            }
            let handedOff = try await awaitHandoff(box, program: game.name, timeout: 360, exitEndsWait: false) {
                let seen = await Task.detached { watch.look() }.value
                box.processList = seen.ps
                box.processFacts = seen.processes
                return watch.runs(in: seen)
            } crashed: { result in
                let current = servedRenderer
                self.crashSuggestion = CrashSuggestion(program: game.name, bottleName: bottle.name,
                                                       renderer: Renderer.suggestion(after: current, d3dmetalAvailable: engine.rendererDir("d3dmetal") != nil, vkd3dAvailable: engine.rendererDir("vkd3d") != nil),
                                                       logPath: result.log.path, current: current, seconds: Int(result.duration),
                                                       alternateEngine: self.alternateEngine(for: bottle), itemID: "steam:\(game.appid)")
            }
            guard handedOff else { return }
            beginSession(GameSession(title: game.name, bottleName: bottle.name, appid: game.appid, rule: watch.rule,
                                     renderer: servedRenderer.rawValue, libraryID: "steam:\(game.appid)", startNotice: entry?.startNotice,
                                     startNoticeMinutes: entry?.startNoticeMinutes), processList: box.processList, processFacts: box.processFacts)
        }
    }

    /// Starts a game Battle.net installed the way Battle.net's own shortcut does
    /// (BattleNetLibrary.launch): the game's launcher hands the request to Battle.net, opening it
    /// when it is not running, and Battle.net starts the game. As for a Steam game, the game's own
    /// processes, found by its folder, decide when "starting" ends, so the launcher exiting once it
    /// has handed over is no crash. Battle.net starts the game with the environment it was itself
    /// started with: a client already running keeps its graphics mode for the game.
    func launchBattleNetGame(_ game: BattleNetGame, item: LibraryItem, in bottle: Bottle, renderer: Renderer? = nil) {
        guard let engine = engine(for: bottle) else { return }
        if runningSessions.contains(where: { $0.libraryID == item.id && $0.bottleName == bottle.name }) {
            fail(HighballError.failed(String(format: L("%@ is already running."), String(describing: game.title))))
            return
        }
        guard let start = BattleNetLibrary.launch(game, client: BattleNetLibrary.client(in: bottle)) else {
            fail(HighballError.failed(String(format: L("%@ has no Battle.net launcher in its folder and Battle.net is not installed in %@. Install Battle.net there, or open the game from Battle.net."), String(describing: game.title), String(describing: bottle.name))))
            return
        }
        let entry = gameDB.entry(for: item)
        // The variables this game's recipe scoped to it (highball#198), as for the other stores.
        let gameEnvironment = bottle.settings.environment(forGame: entry?.id)
        let marks = BattleNetLibrary.sessionMarkers(for: game)
        runBusy(String(format: L("Starting %@"), game.title),
                expected: start.throughClient ? L("Battle.net opens, then press Play there") : L("a cold Battle.net can take a couple of minutes"),
                done: .handedOff,
                stop: .killBottle(bottle, label: L("Stop"))) { [self] in
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            await adoptRuntimesInstalledByGames(in: bottle, engine: engine)
            await removeMacMetadataFiles(from: game.folder, of: game.title)
            if start.throughClient {
                appendLog("\(game.title): no Battle.net launcher in its folder, so Battle.net opens and its Play button starts the game")
            }
            let box = LaunchOutcome()
            let log = logLine(box)
            watchedLaunch(box) {
                try await runner.start(start.executable, arguments: start.arguments, renderer: renderer,
                                       extraEnvironment: gameEnvironment,
                                       workingDirectory: start.executable.deletingLastPathComponent(), onOutput: log)
            }
            let handedOff = try await awaitHandoff(box, program: game.title, timeout: 360, exitEndsWait: false) {
                let processes = await Self.processList()
                box.processList = processes
                return SessionWatch.isAlive(markers: marks.markers, excluding: marks.excluding, ps: processes)
            } crashed: { result in
                let current = renderer ?? bottle.settings.renderer
                self.crashSuggestion = CrashSuggestion(program: game.title, bottleName: bottle.name,
                                                       renderer: Renderer.suggestion(after: current, d3dmetalAvailable: engine.rendererDir("d3dmetal") != nil, vkd3dAvailable: engine.rendererDir("vkd3d") != nil),
                                                       logPath: result.log.path, current: current, seconds: Int(result.duration),
                                                       alternateEngine: self.alternateEngine(for: bottle), itemID: item.id)
            }
            guard handedOff else { return }
            beginSession(GameSession(title: game.title, bottleName: bottle.name, appid: nil, markers: marks.markers, excluding: marks.excluding,
                                     renderer: (renderer ?? bottle.settings.renderer).rawValue, libraryID: item.id,
                                     startNotice: entry?.startNotice, startNoticeMinutes: entry?.startNoticeMinutes), processList: box.processList)
        }
    }

    /// Where a launch reports back. The busy work polls this instead of awaiting the task:
    /// `Task.value` is not cancellation-aware, so racing it against a timer blocked until the
    /// process exited and the hand-off never happened (review, 2026-09-04).
    @MainActor final class LaunchOutcome {
        var result: Result<LaunchResult, Error>?
        /// After the hand-off the process's output goes to its file log only, so a client
        /// that lives for hours cannot rewrite a later operation's stage line.
        var handedOff = false
        /// The existing launch liveness check supplies this; Discord does not run another scan.
        var processList = ""
        /// The environment's processes the last check read, for a wait that knows the game's folder.
        var processFacts: [ProcessFacts] = []
    }

    private func watchedLaunch(_ box: LaunchOutcome, _ body: @escaping @Sendable () async throws -> LaunchResult) {
        Task.detached {
            let outcome: Result<LaunchResult, Error>
            do { outcome = .success(try await body()) } catch { outcome = .failure(error) }
            await MainActor.run { box.result = outcome }
        }
    }

    private func logLine(_ box: LaunchOutcome) -> @Sendable (String) -> Void {
        { line in Task { @MainActor in if !box.handedOff { self.appendLog(line) } } }
    }

    /// `ps` for the liveness checks, never on the main thread.
    private static func processList() async -> String {
        await Task.detached { SessionWatch.currentProcessList() }.value
    }

    /// Polls until the launch hands off (`started`) or ends. A launch that ended is a result:
    /// its own error is thrown, an early crash goes to `crashed` unless the user stopped it.
    /// Returns true on a hand-off. `timeout` nil waits as long as the process lives.
    /// `exitEndsWait` false keeps polling after a clean exit: `steam -applaunch` forwards to a
    /// running client and exits within seconds while the game is still starting.
    private func awaitHandoff(_ box: LaunchOutcome, program: String, timeout: Int?, exitEndsWait: Bool = true,
                              started: () async -> Bool, crashed: (LaunchResult) -> Void) async throws -> Bool {
        var waited = 0
        var exited = false
        while true {
            if !exited, let outcome = box.result {
                switch outcome {
                case .failure(let error): throw error
                case .success(let result):
                    if result.crashedEarly, !stopRequested {
                        // A program that hands itself to its launcher exits at once with an error code
                        // and comes back moments later, started by the launcher: Star Wars Galaxy of
                        // Heroes through the EA app read as a crash and Highball offered another mode
                        // for a game that was running fine (highball-db#566). It gets 20 s to appear.
                        for _ in 0..<10 {
                            if await started() { box.handedOff = true; return true }
                            if stopRequested { return false }
                            try await Task.sleep(for: .seconds(2))
                        }
                        crashed(result); return false
                    }
                    // A launcher that starts the game and exits cleanly between two polls: the
                    // game is already up, and that is the hand-off.
                    if await started() { box.handedOff = true; return true }
                    if exitEndsWait { return false }
                    exited = true
                }
            }
            if await started() { box.handedOff = true; return true }
            if let timeout, waited >= timeout {
                throw HighballError.failed(String(format: L("%@ never started: no process of its own appeared in six minutes. Its log is in Details."), String(describing: program)))
            }
            try await Task.sleep(for: .seconds(2)); waited += 2
        }
    }

    /// Handle an .exe/.msi dropped on a bottle: run it (installer) inside the bottle.
    func runDropped(_ url: URL, in bottle: Bottle, andPin: Bool) {
        guard engine(for: bottle) != nil else { return }
        let ext = url.pathExtension.lowercased()
        if ext == "exe" {
            // A game runs as a session: the app stays free, Stop and the post-play question
            // work, and the window hands off like any other launch (review #4).
            let pin = Pin(name: url.deletingPathExtension().lastPathComponent,
                          path: Pin.storagePath(for: url, driveC: bottle.driveC))
            if andPin {
                var copy = bottle; copy.settings.pins.append(pin); update(copy)
                launch(pin: pin, in: bottles.first { $0.name == bottle.name } ?? copy)
            } else {
                launch(pin: pin, in: bottle)
            }
            return
        }
        // .msi / .bat: an installer, which cannot stop cleanly, so it stays a blocking op.
        guard let engine = engine(for: bottle) else { return }
        runBusy(String(format: L("Running %@"), url.lastPathComponent), stop: .killBottleThenRepair(bottle, label: L("Stop and repair"))) { [self] in
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            let args = ext == "msi" ? ["msiexec", "/i", url.path] : [url.path]
            _ = try await runner.run(args, renderer: .wined3d, label: url.lastPathComponent,
                                     workingDirectory: url.deletingLastPathComponent()) { line in
                Task { @MainActor in self.appendLog(line) }
            }
        }
    }

    func duplicateBottle(_ bottle: Bottle) {
        runBusy(String(format: L("Duplicating the %@ environment"), bottle.name)) { [self] in
            killBottle(bottle)   // flush registry files before copying
            try? await Task.sleep(for: .seconds(1))
            let store = bottleStore, name = bottle.name
            // The copy can be many GB — keep it off the main thread.
            let copy = try await Task.detached { try store.duplicate(name) }.value
            await MainActor.run { self.selectedBottle = copy.name }
        }
    }

    /// Installs an engine again over the copy on disk, for one whose files went missing after it
    /// was installed — an antivirus quarantine emptying parts of Highball's folder, which reaches
    /// the user as Wine failing to find its own DLLs (highball#151, #153). `install` stages a
    /// whole tree and only then replaces the old one, so the id, the bottles on it and their
    /// settings are untouched; accepted licences carry over as they do for an update.
    func reinstallEngine(_ id: String) {
        guard let manifest = manifestForReinstall(id) else {
            fail(HighballError.failed(String(format: L("Highball cannot tell what engine %@ was made of: its manifest is gone too. Quit Highball, move the engines folder inside ~/Library/Application Support/Highball to the Trash, then open Highball again and it installs its engine fresh."), String(describing: id)))); return
        }
        let accepted = Set(engines.flatMap { $0.manifest.acceptedLicenses ?? [] })
        runBusy(String(format: L("Installing engine %@ again"), id), expected: L("usually a few minutes"),
                done: DoneState(title: L("Engine installed again"), ctaTitle: nil, cta: nil),
                stop: .cancelTask(label: L("Stop"))) { [self] in
            // The install swaps the engine directory under whatever runs on it. Nothing should
            // be running on a damaged engine, but the detection is a heuristic, so stop the
            // bottles on it first the way an engine move does, and the swap is safe either way.
            if let damaged = engines.first(where: { $0.id == id }) {
                for bottle in bottles where bottle.settings.engineID == id {
                    try? WineRunner(paths: paths, engine: damaged, bottle: bottle).kill()
                }
            }
            _ = try await engineStore.install(manifest, accepted: accepted) { name, received, total in
                Task { @MainActor in self.reportDownload(name, received: received, total: total) }
            }
            await MainActor.run { self.appendLog("engine \(id) installed again"); self.refresh() }
        }
    }

    /// What to reinstall engine `id` from: its own manifest, or the bundled one when that file
    /// was taken too and it describes the same engine.
    private func manifestForReinstall(_ id: String) -> EngineManifest? {
        if let m = try? EngineManifest.load(from: paths.engine(id).appending(path: "manifest.json")) { return m }
        return Self.bundledManifests.first { $0.id == id }
    }

    func repairBottle(_ bottle: Bottle) {
        _repairBottle(bottle, stop: .killBottle(bottle, label: L("Stop")))
    }
    private func _repairBottle(_ bottle: Bottle, stop: BusyStop?) {
        guard let engine = engine(for: bottle) else { return }
        runBusy(String(format: L("Repairing the %@ environment — re-running the Windows first boot"), bottle.name), stop: stop) { [self] in
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            try? runner.kill()
            try? await Task.sleep(for: .seconds(2))
            // Repair is the escape hatch for a bottle whose 32-bit half never got built (#37);
            // refreshPrefix carries that check.
            try await BottleStore.refreshPrefix(runner: runner, bottle: bottle)
            await MainActor.run { self.appendLog("environment repaired — Windows first boot refreshed") }
        }
    }

    // MARK: Epic

    var epicStore: EpicStore { EpicStore(paths: paths) }

    func epicRefresh() {
        epicSignedIn = epicStore.isAuthenticated
        guard epicSignedIn else {
            epicOwned = []; epicInstalls = [:]; epicMacInstalls = [:]; epicInstallRecords = [:]; epicMacArch = [:]
            epicLibraryLoaded = true
            return
        }
        if !epicOwned.isEmpty { epicLibraryLoaded = true }
        guard !epicFetchInFlight else { return }
        epicFetchInFlight = true
        epicLoading = epicOwned.isEmpty
        Task.detached { [store = epicStore] in
            // nil when legendary could not answer (offline, Epic down): the list shown, the one
            // saved last time, stays, rather than the library emptying.
            let owned = try? store.ownedGames()
            let installed = try? store.installedGames()
            let archs = installed.map(Self.macArchs)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let owned { self.epicOwned = owned.sorted { $0.app_title < $1.app_title } }
                if let installed, let archs { _ = self.applyEpicInstalls(installed, archs: archs) }
                self.epicLoading = false
                self.epicFetchInFlight = false
                self.epicLibraryLoaded = true
                self.rebuildLibrary()   // Epic results arrive after refresh(); fold them in
                if owned != nil { self.saveLibraryCache() }
                self.offerKeptEpicSaves()
            }
        }
    }

    /// Installed *in this bottle* — a game legendary installed into another bottle's
    /// drive_c is not playable here.
    func epicInstalled(_ appName: String, in bottle: Bottle) -> Bool {
        guard let path = epicInstalls[appName] else { return false }
        return EpicStore.isInstalled(path: path, inDriveC: bottle.driveC)
    }

    /// Moves one installed Epic game into another environment, where it then plays with that
    /// environment's engine and settings while its other games stay put (highball#566: a player
    /// testing one game on Wine 11 had to edit Legendary's files by hand). The game's home is its
    /// folder, so moving the folder is the whole move.
    /// The program a library item stands for, read off its environment's saved list.
    func pin(for item: LibraryItem) -> Pin? {
        guard item.source == .pin, let id = item.pinID else { return nil }
        return bottles.first { $0.name == item.bottleName }?.settings.pins.first { $0.id == id }
    }

    /// A program added by hand that lives outside its environment moves to another one: its entry
    /// leaves this environment's list for the other's under the same uuid, so its name, cover and
    /// hidden mark follow (PinID), and LibraryStore.rekey takes its last play, mode, arguments and
    /// display along. It then plays with that environment's engine and settings. Moving meant
    /// editing both bottle.json files by hand (highball#753).
    func moveProgram(_ item: LibraryItem, to dest: Bottle) {
        guard let pin = pin(for: item), pin.isOutsideEnvironment,
              var source = bottles.first(where: { $0.name == item.bottleName }),
              var target = bottles.first(where: { $0.name == dest.name }), target.name != source.name else { return }
        if runningSessions.contains(where: { $0.libraryID == item.id }) {
            fail(HighballError.failed(String(format: L("%@ is running. Quit it first, then move it."), item.title)))
            return
        }
        target.settings.pins.removeAll { $0.id == pin.id }
        target.settings.pins.append(pin)
        source.settings.pins.removeAll { $0.id == pin.id }
        do {
            try bottleStore.update(target)
            try bottleStore.update(source)
        } catch { fail(error, bottle: source); refresh(); return }
        let store = libraryStore
        store.rekey(from: item.id, to: "pin:\(target.name):\(pin.id.uuidString)", bottle: target.name)
        libraryPlays = store.load()
        libraryOverrides = store.rendererOverrides()
        libraryLaunchArgs = store.launchArguments()
        libraryDisplays = store.displayChoices()
        appendLog("moved the program \(pin.name) from '\(source.name)' to '\(target.name)'")
        refresh()
    }

    func moveEpicGame(_ item: LibraryItem, to dest: Bottle) {
        guard let appName = item.epicAppName, let path = epicInstalls[appName] else { return }
        if runningSessions.contains(where: { $0.libraryID == item.id }) {
            fail(HighballError.failed(String(format: L("%@ is running. Quit it first, then move it."), item.title)))
            return
        }
        runBusy(String(format: L("Moving %@ to '%@'"), item.title, dest.name),
                done: DoneState(title: String(format: L("%@ now plays in '%@'"), item.title, dest.name), ctaTitle: nil, cta: nil)) { [self] in
            let store = epicStore
            let refused = try await Task.detached {
                try store.move(appName, from: path, into: dest) { line in Task { @MainActor in self.appendLog(line) } }
            }.value
            if refused == nil, let from = bottles.first(where: { EpicStore.isInstalled(path: path, inDriveC: $0.driveC) }) {
                EpicSaves.moveHistory(app: appName, from: from.driveC, to: dest.driveC)
            }
            await MainActor.run { self.epicRefresh() }
            if let refused { throw HighballError.failed(String(format: L("%@ could not move. %@"), item.title, refused)) }
        }
    }

    func epicSignIn(code: String) {
        runBusy(L("Connecting your Epic account"), stop: .cancelTask(label: L("Stop"))) { [self] in
            let store = epicStore
            _ = try await store.ensureInstalled()
            try await Task.detached { try store.authenticate(code: code) }.value
            await MainActor.run { self.epicRefresh() }
        }
    }

    /// Disconnects Epic. The store card had no way back to the sheet once connected, so a player
    /// whose session Epic stopped accepting could neither connect again nor leave (highball#708).
    /// legendary's `auth` keeps a session that still works and only takes a new code once the old
    /// one is gone, so this is also the way to switch accounts.
    func epicSignOut() {
        let store = epicStore
        Task { [self] in
            await Task.detached { try? store.logout() }.value
            epicRefresh()
            saveLibraryCache()
        }
    }

    /// The Epic install running now, for the strip's Stop and for quitting the app (highball#323).
    @ObservationIgnored private var epicInstallControl: LegendaryControl?

    func epicInstall(_ game: EpicStore.Game, in bottle: Bottle) {
        epicDownload(title: String(format: L("Installing %@"), game.app_title), history: (game.app_name, bottle.driveC)) { store, control, onLine in
            try store.install(game.app_name, into: bottle, control: control, onLine: onLine)
        }
    }

    /// One legendary download under the strip (an install of either build): progress, Stop as a
    /// Ctrl-C that keeps the progress, and legendary's refusals turned into sentences. `wrap`
    /// runs around the download inside the same task (EpicBuildSwitch, when replacing a build).
    private func epicDownload(title: String, history: (app: String, driveC: URL)? = nil,
                              wrap: (@MainActor (_ download: @escaping @MainActor () async throws -> Void) async throws -> Void)? = nil,
                              install: @escaping @Sendable (EpicStore, LegendaryControl, @escaping @Sendable (String) -> Void) throws -> Int32) {
        let control = LegendaryControl()
        runBusy(title, expected: L("a large download; you can leave it running"),
                stop: .cancelTask(label: L("Stop")), cleanup: { [weak self] in self?.epicInstallControl = nil }) { [self] in
            let download: @MainActor () async throws -> Void = { [self] in
                epicInstallControl = control
                let store = epicStore
                epicDownloadTotal = nil
                let refused = OSAllocatedUnfairLock(initialState: false)
                let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
                let tail = LegendaryTail()
                // What changes in an environment's game folder while legendary installs or updates
                // it is legendary's, not saves (EpicSaves.historyFile).
                let start = Date()
                func record(finished: Bool) {
                    if let history { EpicSaves.recordInstall(app: history.app, driveC: history.driveC, start: start, end: Date(), finished: finished) }
                }
                // Stop cancels this task, and the cancellation reaches legendary as a Ctrl-C, which
                // keeps the download's progress for the next Install.
                let status: Int32
                do {
                    status = try await withTaskCancellationHandler {
                        try await Task.detached {
                            try install(store, control) { line in
                                if EpicStore.refusedForLock(line) { refused.withLock { $0 = true } }
                                if let why = EpicStore.installFailure(line) { failure.withLock { if $0 == nil { $0 = why } } }
                                tail.append(line)
                                Task { @MainActor in self.appendLog(line); self.reportEpicDownload(line) }
                            }
                        }.value
                    } onCancel: { control.stop() }
                } catch {
                    record(finished: false)
                    throw error
                }
                record(finished: status == 0 && !refused.withLock({ $0 }) && !Task.isCancelled)
                try Task.checkCancellation()
                if refused.withLock({ $0 }) {
                    throw HighballError.failed(L("Another Epic download is still running, and legendary installs one game at a time. If Highball shows none, one started before Highball last quit is still going, so quit legendary in Activity Monitor and press Install again."))
                }
                guard status == 0 else {
                    if let why = failure.withLock({ $0 }) { throw HighballError.failed(why) }
                    throw HighballError.processFailed(command: "epic install", status: status, output: tail.text)
                }
            }
            if let wrap { try await wrap(download) } else { try await download() }
            await MainActor.run { self.epicRefresh() }
        }
    }

    /// Epic games whose Mac build legendary installed, by app name, with where (one build per
    /// game in legendary: such a game has no Windows install).
    var epicMacInstalls: [String: String] = [:]
    /// legendary's install records by app name (installed size, save folder), for the game page.
    @ObservationIgnored var epicInstallRecords: [String: EpicStore.InstalledGame] = [:]
    /// What each installed Epic Mac build is built for, read once per refresh, not per render.
    var epicMacArch: [String: MacBinaryArch] = [:]

    /// Splits legendary's records into the Windows and Mac builds (one per game). Whether the
    /// library changed.
    private func applyEpicInstalls(_ installed: [EpicStore.InstalledGame], archs: [String: MacBinaryArch]) -> Bool {
        let windows = EpicStore.installMap(installed.filter { !$0.isMac }), mac = EpicStore.installMap(installed.filter(\.isMac))
        epicInstallRecords = Dictionary(installed.map { ($0.app_name, $0) }, uniquingKeysWith: { a, _ in a })
        guard windows != epicInstalls || mac != epicMacInstalls || archs != epicMacArch else { return false }
        epicInstalls = windows; epicMacInstalls = mac; epicMacArch = archs
        return true
    }

    nonisolated private static func macArchs(_ installed: [EpicStore.InstalledGame]) -> [String: MacBinaryArch] {
        Dictionary(installed.filter(\.isMac).compactMap { record in
            record.install_path.map { (record.app_name, MacBinaryArch.ofApp(at: URL(fileURLWithPath: $0))) }
        }, uniquingKeysWith: { a, _ in a })
    }

    /// The Windows build is installed and legendary keeps one build per game: switching asks
    /// first (the Windows copy is removed once the Mac one is in, its settings stay).
    var pendingEpicMacSwitch: LibraryItem?
    /// An Epic Mac build the player asked to remove: asked first, it is a long download back.
    var pendingEpicMacUninstall: LibraryItem?
    /// An Epic game whose installed Mac build does not run (32-bit), switching to the Windows one:
    /// asked first, as the Mac build is removed.
    var pendingEpicWindowsSwitch: LibraryItem?

    /// Removes an Epic game's installed build through legendary (one per game), its lines in the log.
    private func legendaryUninstall(_ app: String) async throws {
        let store = epicStore
        let tail = LegendaryTail()
        let log: @Sendable (String) -> Void = { line in tail.append(line); Task { @MainActor in self.appendLog(line) } }
        let status: Int32 = try await Task.detached { try store.uninstall(app, onLine: log) }.value
        guard status == 0 else { throw HighballError.processFailed(command: "legendary uninstall", status: status, output: tail.text) }
    }

    /// Replaces an Epic game's Mac build with the Windows one in the default environment
    /// (legendary keeps one build per game), through EpicBuildSwitch: the Mac files stay until
    /// the Windows build is in, and a Stop or a failure puts the Mac build back as it was.
    func epicSwitchToWindows(_ item: LibraryItem) {
        guard let app = item.epicAppName, let game = epicOwned.first(where: { $0.app_name == app }),
              refuseWhileRunning(item) else { return }
        guard let bottle = defaultBottle else {
            fail(HighballError.failed(L("Make an environment first: the Windows version installs into one.")))
            return
        }
        epicDownload(title: String(format: L("Installing %@"), game.app_title), history: (app, bottle.driveC),
                     wrap: epicBuildSwitch(item, app: app, oldPath: epicMacInstalls[app], oldPlatform: "Mac", hasNewBuild: { true })) { store, control, onLine in
            try store.install(app, into: bottle, control: control, onLine: onLine)
        }
    }

    /// Installs an Epic game's Mac build. With the Windows build installed, the player says yes
    /// first (pendingEpicMacSwitch) and EpicBuildSwitch replaces it. Before anything changes,
    /// legendary is asked whether Epic has a Mac build for this account: with none, its install
    /// would fall back to the Windows build and put it in the Mac games folder, outside every
    /// environment (EpicStore.installMac stops that). The Windows files stay until the Mac build
    /// is in, and a Stop or a failure puts the Windows build back as it was.
    func epicInstallMac(_ item: LibraryItem, replacingWindows: Bool = false) {
        guard let app = item.epicAppName else { return }
        if item.installed && !replacingWindows { pendingEpicMacSwitch = item; return }
        guard refuseWhileRunning(item) else { return }
        let store = epicStore
        let hasMac: @MainActor () async throws -> Bool = { [self] in
            stage = L("Asking Epic about the Mac version")
            do {
                return try await Task.detached { try store.hasMacBuild(app) }.value
            } catch {
                appendLog("\(item.title): legendary info --platform Mac failed: \(error)")
                throw HighballError.failed(L("Highball could not ask Epic whether a Mac build of this game is there to download, so nothing was changed. Check your connection, then try again."))
            }
        }
        epicDownload(title: String(format: L("Installing the Mac version of %@"), item.title),
                     wrap: epicBuildSwitch(item, app: app, oldPath: replacingWindows ? epicInstalls[app] : nil,
                                           oldPlatform: "Windows", hasNewBuild: hasMac)) { store, control, onLine in
            try store.installMac(app, control: control, onLine: onLine)
        }
    }

    /// The EpicBuildSwitch steps around `epicDownload`'s download. `oldPath`, the installed
    /// build's folder; nil when there is none to replace. The old files are deleted only from a
    /// folder Highball installs into.
    private func epicBuildSwitch(_ item: LibraryItem, app: String, oldPath: String?, oldPlatform: String,
                                 hasNewBuild: @escaping @MainActor () async throws -> Bool)
        -> @MainActor (_ download: @escaping @MainActor () async throws -> Void) async throws -> Void {
        let store = epicStore
        let log: @Sendable (String) -> Void = { line in Task { @MainActor in self.appendLog(line) } }
        let roots = epicInstallRoots
        let removing = oldPlatform == "Mac" ? String(format: L("Removing the Mac version of %@"), item.title)
                                            : String(format: L("Removing the Windows version of %@"), item.title)
        return { [self] download in
            let steps = EpicBuildSwitch.Steps(
                hasNewBuild: hasNewBuild,
                // legendary's record of the old build is kept aside first (EpicStore.saveRecord),
                // so the undo puts it back from disk: no sign-in, no network, either build.
                dropOldRecord: oldPath.map { _ in { [self] in
                    stage = removing
                    try await Task.detached { try store.saveRecord(app) }.value
                    let tail = LegendaryTail()
                    let status = try await Task.detached { try store.forgetRecordKeepingFiles(app, onLine: { tail.append($0); log($0) }) }.value
                    guard status == 0 else {
                        _ = try? await Task.detached { try store.restoreSavedRecord(app) }.value
                        throw HighballError.processFailed(command: "legendary uninstall --keep-files", status: status, output: tail.text)
                    }
                    // legendary exits 0 without touching its records when another legendary holds
                    // its lock: the switch goes on only once the record is really gone.
                    guard await Task.detached(operation: { store.recordsGame(app) }).value == false else {
                        _ = try? await Task.detached { try store.restoreSavedRecord(app) }.value
                        throw HighballError.failed(String(format: L("The Epic tools didn't let go of %@'s installed version (another of their tasks may be running), so nothing was changed. Try again in a moment."), item.title))
                    }
                } },
                install: download,
                restoreOldRecord: { [self] in
                    guard let oldPath else { return }
                    do {
                        let back = try await Task.detached { try store.restoreSavedRecord(app) }.value
                        appendLog(back ? "\(item.title): the \(oldPlatform) version is back as it was"
                                       : "\(item.title): legendary records the game already, so its record was left as it is")
                    } catch {
                        appendLog("\(item.title): could not put the \(oldPlatform) version's record back yet (\(error.localizedDescription)); its files are still in \(oldPath), and Highball finishes this when it next opens")
                        epicRefresh()
                        // The alert says this, not only the download's error: the game is missing
                        // from Epic's list until the next launch puts it back.
                        throw HighballError.failed(String(format: L("The switch didn't finish, and the %@ version couldn't be put back yet, so %@ is missing from Epic's list until Highball next opens. Its files are still in %@."), oldPlatform, item.title, oldPath))
                    }
                    epicRefresh()
                },
                deleteOldFiles: { [self] in
                    guard let oldPath else { return }
                    stage = removing
                    let result = await Task.detached { store.deleteOldBuild(app, at: oldPath, roots: roots) }.value
                    appendLog(Self.oldBuildDeletionLine(item.title, platform: oldPlatform, path: oldPath, result))
                })
            do { try await EpicBuildSwitch.run(steps) } catch EpicBuildSwitch.Failure.noNewBuild {
                throw HighballError.failed(L("Epic lists a Mac version of this game, but has no Mac build to download for your account, so nothing was changed."))
            }
        }
    }

    @ObservationIgnored private var epicSwitchesFinished = false

    /// The folders Highball installs Epic builds into: an old build's files are deleted only from
    /// inside one of them (EpicBuildSwitch.isSafeToDelete).
    private var epicInstallRoots: [URL] {
        bottles.map { $0.driveC.appending(path: "Games", directoryHint: .isDirectory) } + [GOGStore.macGamesDir]
    }

    /// Completes a build switch Highball quit in the middle of (EpicStore.switchesInFlight), off
    /// the main thread, then runs `then` (the Epic refresh, so it sees a record put back): the old
    /// build's record goes back from where the switch kept it, or, when legendary records the new
    /// build in another folder, the old build's files go as legendary's uninstall deletes them
    /// (EpicStore.finishSwitch, deleteOldBuild). Once, at launch.
    private func finishEpicSwitches(then: @escaping @MainActor () -> Void) {
        guard !epicSwitchesFinished else { then(); return }
        epicSwitchesFinished = true
        let store = epicStore, roots = epicInstallRoots
        Task { [self] in
            let lines = await Task.detached { () -> [String] in
                var lines: [String] = []
                for app in store.switchesInFlight() {
                    do {
                        switch try store.finishSwitch(app) {
                        case .restored:
                            lines.append("\(app): a switch between Epic builds did not finish, so the old build is back as it was")
                        case .deleteOldBuild(let oldPath):
                            lines.append("\(app): a switch between Epic builds finished as Highball quit; deleting the old build's files in \(oldPath)")
                            lines.append(Self.oldBuildDeletionLine(app, platform: nil, path: oldPath,
                                                                   store.deleteOldBuild(app, at: oldPath, roots: roots)))
                        case .unreadable:
                            lines.append("\(app): a switch between Epic builds did not finish, and legendary's installed.json could not be read, so nothing was changed; Highball tries again when it next opens")
                        case .leftAsItWas:
                            break
                        }
                    } catch {
                        lines.append("\(app): a switch between Epic builds did not finish, and its old record could not go back yet (\(error.localizedDescription)); Highball tries again when it next opens")
                    }
                }
                return lines
            }.value
            lines.forEach(appendLog)
            then()
        }
    }

    /// The log line for an old build's files after a switch (EpicStore.deleteOldBuild).
    nonisolated static func oldBuildDeletionLine(_ name: String, platform: String?, path: String,
                                                 _ result: EpicStore.OldBuildDeletion) -> String {
        let build = platform.map { "old \($0) files" } ?? "old build's files"
        switch result {
        case .deleted(let files, 0):
            return "\(name): deleted the \(build) in \(path) (\(files) files from its manifest; anything else the game wrote there stays)"
        case .deleted(let files, let failed):
            return "\(name): deleted \(files) of the \(build) in \(path); \(failed) could not be deleted and stay there"
        case .outsideGameFolders:
            return "\(name): left the \(build) in \(path), outside Highball's game folders"
        case .noFileList(let why):
            return "\(name): left the \(build) in \(path): legendary could not list them (\(why)), so nothing there was deleted"
        case .stillRecorded:
            return "\(name): left the \(build) in \(path): legendary still records the game there, so it is the installed build"
        case .recordsUnreadable:
            return "\(name): left the \(build) in \(path): legendary's install records could not be read; Highball looks again when it next opens"
        }
    }

    /// Starts an Epic game's Mac build the way legendary launches it, with the sign-in arguments
    /// Epic's own launcher passes (single use, fetched right before). On the strip, as the GOG
    /// Mac build and the Windows build start: legendary takes seconds to answer, and a second
    /// Play meanwhile finds Highball busy and starts nothing, where it used to start a second
    /// copy. A failure reaches the alert, not only the log. The game runs until nothing runs from
    /// its folder (watchEpicMacGame), a launcher's hand-over included.
    func epicPlayMac(_ item: LibraryItem, updateAction: EpicLaunchUpdateAction = .check) {
        guard let app = item.epicAppName else { return }
        if macGameProcesses[item.id] != nil {
            fail(HighballError.failed(String(format: L("%@ is already running."), String(describing: item.title))))
            return
        }
        let store = epicStore
        let game = epicOwned.first { $0.app_name == app }
        runBusy(String(format: L("Starting %@"), item.title), done: .handedOff, stop: .cancelTask(label: L("Stop"))) { [self] in
            let installFolder = try await Task.detached { try store.macInstallForLaunch(app) }.value
            if let installFolder {
                guard try await epicPrepareToPlay(app, title: item.title, install: installFolder, platform: "Mac", driveC: nil,
                                                 action: updateAction, resume: { [weak self] in self?.epicPlayMac(item, updateAction: $0) }) else { return }
            }
            let offline = epicConnectivity.isOffline
            // Saves come down from Epic's cloud first, as for the Windows build (epicPlay), and go
            // back up once the game has ended, only when this check left both sides safe to.
            var uploadAfter = false
            if let game, let installFolder, !offline, epicSignedIn, !epicCloudSavesOff.contains(app),
               await Task.detached(operation: { EpicSaves(store: store).supportsCloudSaves(app, mac: true) }).value {
                stage = L("Bringing your saves down from Epic")
                uploadAfter = try await epicSync(game, install: installFolder, in: nil, direction: .download, beforePlay: true)
            }
            try Task.checkCancellation()
            macLaunchedAt[item.id] = Date()
            appendLog("\(item.title): opening the Mac version")
            // A fresh single-use token, after the sync (which may wait on a question).
            let info = try await Task.detached { try store.macLaunchInfo(app, offline: offline) }.value
            try Task.checkCancellation()
            let p = Process()
            p.executableURL = info.executable
            p.arguments = info.arguments
            p.currentDirectoryURL = info.workingDirectory
            p.environment = ProcessInfo.processInfo.environment.merging(info.environment) { $1 }
            do { try p.run() } catch {
                throw HighballError.failed(String(format: L("The Mac version of %@ did not start: %@"), item.title, error.localizedDescription))
            }
            macGameProcesses[item.id] = p
            recordPlay(item)
            // Without a recorded folder, watch the app Legendary actually launches.
            let folder = installFolder
                ?? sequence(first: info.executable, next: { $0.pathComponents.count > 1 ? $0.deletingLastPathComponent() : nil })
                    .first { $0.pathExtension == "app" }
            watchEpicMacGame(p, item: item, folder: folder) { [weak self] in
                guard uploadAfter, let game, let installFolder else { return }
                _ = try? await self?.epicSync(game, install: installFolder, in: nil, direction: .upload, beforePlay: false)
            }
        }
    }

    /// Once an Epic Mac build quits, as for a GOG one (watchMacGame): the process Highball started
    /// may be a launcher that hands over to the game and exits at once, so its entry in
    /// macGameProcesses, which keeps a second Play from starting another copy, stays until
    /// nothing runs from the game's folder (MacGameWatch). Never the Mac games folder itself,
    /// which holds every other game.
    private func watchEpicMacGame(_ process: Process, item: LibraryItem, folder: URL?,
                                  then afterward: @escaping @MainActor () async -> Void) {
        let watched = folder.flatMap { $0.standardizedFileURL.path == GOGStore.macGamesDir.standardizedFileURL.path ? nil : $0 }
        Task.detached { [weak self] in
            if await Self.macGameEnd(of: process, watching: watched) {
                await self?.appendLog("\(item.title): the Mac version handed over to another app, which has now quit too")
            }
            await self?.epicMacGameEnded(item)
            await afterward()   // the saves going back up
        }
    }

    private func epicMacGameEnded(_ item: LibraryItem) { macGameProcesses[item.id] = nil }

    // MARK: Mac games opened outside Highball

    static let relaunchDefaultsKey = "openMacGamesThroughHighball"
    /// Off unless turned on in Settings: closing an app the player opened is a surprise otherwise.
    static var relaunchEnabled: Bool { UserDefaults.standard.bool(forKey: relaunchDefaultsKey) }
    @ObservationIgnored private var macLaunchObserver: NSObjectProtocol?
    @ObservationIgnored private var relaunching: Set<String> = []
    /// When Highball last started each Mac game, and last closed one to start it again: a launch
    /// near either is Highball's own (a game whose app hands over to another process) and is left
    /// alone, so the watcher can never loop.
    @ObservationIgnored private var macLaunchedAt: [String: Date] = [:]
    @ObservationIgnored private var macRelaunchedAt: [String: Date] = [:]

    /// A GOG or Epic Mac game opened from Applications, the Dock or Spotlight starts without
    /// what Highball brings (comet, which a game looks for only at startup, the save sync and its
    /// backups, Epic's sign-in). With the setting on, such a launch is closed within its first
    /// seconds and started again through Highball. Never one Highball started, and never one
    /// running for longer than a few seconds.
    private func startMacLaunchWatch() {
        guard macLaunchObserver == nil else { return }
        macLaunchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.macAppLaunched(app) }
        }
    }

    private func macAppLaunched(_ app: NSRunningApplication) {
        guard Self.relaunchEnabled, let bundle = app.bundleURL?.standardizedFileURL.path else { return }
        guard let item = libraryItems.first(where: { item in
            guard (item.source == .gog || item.source == .epic), let folder = macFolder(for: item)?.standardizedFileURL.path else { return false }
            return MacRelaunch.opens(bundle: bundle, from: folder)
        }), !relaunching.contains(item.id) else { return }
        relaunching.insert(item.id)
        // A moment for Highball's own launch to be recorded (Epic's is, once legendary answers).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            defer { self.relaunching.remove(item.id) }
            guard self.relaunchShouldTakeOver(app, item: item) else { return }
            self.macRelaunchedAt[item.id] = Date()
            self.appendLog("\(item.title) was opened outside Highball; starting it again through Highball")
            app.terminate()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                if !app.isTerminated { app.forceTerminate() }
                try? await Task.sleep(for: .seconds(0.5))
                // A task can take the strip in these seconds, and Play then starts nothing: the
                // game was closed, so it waits for the strip, up to a minute, then says so.
                for _ in 0..<60 where self?.busy == true { try? await Task.sleep(for: .seconds(1)) }
                guard let self else { return }
                if busy { appendLog("\(item.title) was closed to start through Highball, but Highball stayed busy; press Play"); return }
                playOnMac(item)
            }
        }
    }

    /// Whether to close a game just opened outside Highball (MacRelaunch.shouldTakeOver, which
    /// the tests cover): what Highball knows of the game and the app, whether it can start the
    /// game again right now, and whether its start adds anything.
    private func relaunchShouldTakeOver(_ app: NSRunningApplication, item: LibraryItem) -> Bool {
        let canStart: Bool
        switch item.source {
        case .gog: canStart = item.gogID.flatMap { gogMacInstalled[$0]?.app } != nil
        case .epic: canStart = item.epicAppName.flatMap { epicMacInstalls[$0] } != nil
        default: canStart = false
        }
        return MacRelaunch.shouldTakeOver(now: Date(), gameRunning: macGameProcesses[item.id] != nil,
                                          startedAt: macLaunchedAt[item.id], takenOverAt: macRelaunchedAt[item.id],
                                          appLaunchedAt: app.launchDate, appTerminated: app.isTerminated,
                                          busy: busy, canStart: canStart, highballAdds: highballAddsToMacLaunch(item))
    }

    /// What Highball's start brings that a launch from outside lacks: comet or the save sync for
    /// a GOG game, when signed in and not turned off for it; Epic's sign-in for an Epic one.
    private func highballAddsToMacLaunch(_ item: LibraryItem) -> Bool {
        switch item.source {
        case .gog:
            guard gogSignedIn, let id = item.gogID else { return false }
            return gogSettings.cometOff[id] == nil || !gogSettings.cloudSavesOff.contains(id)
        case .epic: return epicSignedIn
        default: return false
        }
    }

    /// Removes an Epic game's Mac build through legendary, so its library stays right.
    func epicUninstallMac(_ item: LibraryItem) {
        guard let app = item.epicAppName, refuseWhileRunning(item) else { return }
        runBusy(String(format: L("Removing the Mac version of %@"), item.title), expected: nil) { [self] in
            try await legendaryUninstall(app)
            await MainActor.run { self.epicRefresh() }
        }
    }

    /// An Epic game the player is asked about before it is removed: nothing tells the files the
    /// game wrote in its install folder from legendary's (no manifest, and installed before
    /// Highball kept a history), so Keep can't copy them. Nothing is removed until they agree.
    struct EpicRemovalWithoutCopy {
        let app: String
        let title: String
        let bottle: Bottle
    }
    var epicRemovalWithoutCopy: EpicRemovalWithoutCopy?

    /// The player agreed to remove the Epic game without a copy of its install folder.
    func epicRemoveWithoutCopy() {
        guard let pending = epicRemovalWithoutCopy else { return }
        epicRemovalWithoutCopy = nil
        appendLog("\(pending.title): removing it without a copy of what it wrote in its folder, as asked")
        epicUninstall(pending.app, title: pending.title, in: pending.bottle, deleteSaves: false, agreed: true)
    }

    /// Removes an Epic game through legendary, so its library stays right. Keep save data (the
    /// default) first copies, as kept backups, the game's Epic save folder and every file the game
    /// wrote in its install folder (EpicSaves.gameFiles), and stops if a copy fails; a later
    /// install is offered them back. When nothing tells the game's files apart, the player is
    /// asked first (epicRemovalWithoutCopy); `agreed` is their go-ahead. `deleteSaves` copies
    /// nothing and also deletes the save folder when it lies inside the environment
    /// (EpicSaves.removeSaves). What follows the uninstall waits for legendary's record of the
    /// game to be gone, not the folder: legendary leaves the folder when the game wrote files in it.
    private func epicUninstall(_ app: String, title: String, in bottle: Bottle, deleteSaves: Bool, agreed: Bool = false) {
        let store = epicStore
        let install = epicInstalls[app].map { URL(fileURLWithPath: $0, isDirectory: true) }
        // Resolving the save folder runs legendary's sync-saves (moving nothing), which a player
        // who turned Sync saves with Epic off didn't ask for.
        let resolve = !epicCloudSavesOff.contains(app)
        runBusy(String(format: L("Removing %@"), title),
                done: DoneState(title: String(format: L("%@ removed"), title), ctaTitle: nil, cta: nil),
                stop: .cancelTask(label: L("Stop"))) { [self] in
            let saves = EpicSaves(store: store), prefix = bottle.url
            let log: @Sendable (String) -> Void = { line in Task { @MainActor in self.appendLog(line) } }
            var saveFolder: URL?
            var kept: [KeptSaves.Entry] = []
            if let install, EpicStore.isInstalled(path: install.path, inDriveC: bottle.driveC) {
                stage = L("Finding the game's saves")
                saveFolder = await Task.detached { saves.uninstallSaveFolder(app, install: install, prefix: prefix, resolve: resolve, onLine: log) }.value
                try checkStopped()
                if !deleteSaves {
                    let gameFiles = await Task.detached { saves.gameFiles(app, install: install, prefix: prefix) }.value
                    try checkStopped()
                    if gameFiles == nil, !agreed {
                        epicRemovalWithoutCopy = EpicRemovalWithoutCopy(app: app, title: title, bottle: bottle)
                        busyDoneOverride = .handedOff   // the question takes over; nothing was removed
                        return
                    }
                    // These would go with the game, so they are copied before anything runs, and a
                    // failed copy stops the removal. Never pruned.
                    stage = L("Keeping a copy of the game's saves")
                    kept = try await Task.detached {
                        try saves.backUpForUninstall(app, install: install, prefix: prefix, saveFolder: saveFolder, gameFiles: gameFiles)
                    }.value
                    try checkStopped()   // a detached copy runs on through a Stop: nothing is removed after one
                    for entry in kept {
                        let (files, bytes) = SaveBackups.contents(of: entry.backup)
                        let what = entry.name == EpicSaves.gameFolderName ? "the game wrote in its folder" : "in its save folder"
                        appendLog("\(title): \(files) file\(files == 1 ? "" : "s") \(what) (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))) copied to \(entry.backup.path)")
                    }
                }
            }
            try checkStopped()
            appendLog("\(title): asking the Epic tools to uninstall it")
            _ = try await Task.detached { try store.uninstall(app, onLine: log) }.value
            // legendary's records unreadable: the folder vanishing is all there is to go by.
            let uninstalled = store.isRecorded(app).map { !$0 } ?? install.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
            if install != nil, !uninstalled {
                appendLog("\(title): the Epic tools still list it as installed, so no saves were kept or deleted")
            }
            if let install, uninstalled {
                EpicSaves.forgetHistory(app: app, driveC: bottle.driveC)
                if deleteSaves, let saveFolder {
                    if saves.removeSaves(app, folder: saveFolder, install: install, prefix: prefix) {
                        appendLog("\(title): saves at \(saveFolder.path) deleted, as asked")
                    } else if FileManager.default.fileExists(atPath: saveFolder.path) {
                        appendLog("\(title): saves at \(saveFolder.path) left in place: they are outside this environment, or hold other things Highball keeps")
                    }
                } else if deleteSaves {
                    appendLog("\(title): Highball found no save folder for it to delete, so no saves outside the game's folder were deleted")
                }
                // Recorded once legendary's record is gone, so this install is never offered its own saves.
                saves.keep(kept, of: app)
                // What legendary didn't install keeps its folder, which a reinstall there can't use.
                if FileManager.default.fileExists(atPath: install.path) {
                    // legendary's own records, read locally and off the main actor; when they can't
                    // be read, nothing tells whether another game is inside, so the folder stays.
                    let prefix = bottle.url
                    let removed = await Task.detached { () -> Bool? in
                        guard let records = store.installRecords() else { return nil }
                        let others = records.values.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
                        return saves.removeLeftover(install, prefix: prefix, stillInstalled: others)
                    }.value
                    switch removed {
                    case true?: appendLog("\(title): removed the folder the Epic tools left at \(install.path)")
                    case false?: appendLog("\(title): the Epic tools left \(install.path), with files they didn't install; Highball leaves it, as it holds more than this game")
                    case nil: appendLog("\(title): the Epic tools left \(install.path); Highball couldn't read their install records, so it leaves the folder")
                    }
                }
            }
            await MainActor.run { self.refresh() }
        }
    }

    /// Saves an uninstall kept, offered to a new install of the game (EpicSaves.keep).
    struct EpicSavesToPutBack {
        let app: String
        let title: String
        let install: URL
        let bottle: Bottle
        let kept: KeptSaves
    }
    var epicSavesToPutBack: EpicSavesToPutBack?

    /// Installs whose put-back question was answered Not now, as GOG's (gogPutBackLater).
    private var epicPutBackLater: Set<String> = []

    /// Offers, once per install, to put back saves an uninstall kept of the same game. Only for
    /// an install Highball made (EpicSaves.history), and while the game isn't running.
    private func offerKeptEpicSaves() {
        guard epicSavesToPutBack == nil else { return }
        let all = EpicSaves(store: epicStore).keptSaves()   // one read, not one per installed game
        guard !all.isEmpty else { return }
        for (app, path) in epicInstalls.sorted(by: { $0.key < $1.key }) {
            let install = URL(fileURLWithPath: path, isDirectory: true)
            guard let bottle = bottles.first(where: { EpicStore.isInstalled(path: path, inDriveC: $0.driveC) }),
                  let kept = KeptSavesFile.toOffer(all[app], install: install),
                  !epicPutBackLater.contains(install.standardizedFileURL.path),
                  EpicSaves.history(app: app, driveC: bottle.driveC).firstSetup != nil,
                  !runningSessions.contains(where: { $0.libraryID == "epic:\(app)" }) else { continue }
            let title = epicOwned.first { $0.app_name == app }?.app_title ?? app
            epicSavesToPutBack = EpicSavesToPutBack(app: app, title: title, install: install, bottle: bottle, kept: kept)
            return
        }
    }

    /// The answer to the put-back question, as GOG's: Not now asks again the next time Highball
    /// starts, the other two answer that install for good.
    func epicPutBackSaves(_ answer: PutBackAnswer) {
        guard let pending = epicSavesToPutBack else { return }
        epicSavesToPutBack = nil
        let saves = EpicSaves(store: epicStore)
        if answer == .notNow {
            epicPutBackLater.insert(pending.install.standardizedFileURL.path)
        } else {
            saves.markAsked(pending.app, install: pending.install)
        }
        guard answer == .putBack else { offerKeptEpicSaves(); return }
        Task {
            do {
                let count = try await Task.detached { try saves.putBack(pending.kept, app: pending.app, install: pending.install, prefix: pending.bottle.url) }.value
                appendLog("\(pending.title): \(count) saved file\(count == 1 ? "" : "s") put back from \(pending.kept.date.formatted()), what was there copied to save-backups first")
            } catch {
                fail(HighballError.failed(String(format: L("Highball could not put back all of %@'s saves: %@"), pending.title, error.localizedDescription)))
            }
            offerKeptEpicSaves()
        }
    }

    /// Quitting the app stops an Epic download the way Stop does, so it never runs on alone,
    /// holding legendary's install lock with nothing on screen to stop it (highball#323).
    func stopEpicInstall() { epicInstallControl?.stop(); epicUpdateCheckControl?.stop() }

    @ObservationIgnored private let epicConnectivity = EpicConnectivity()
    @ObservationIgnored private var epicUpdateCheckControl: LegendaryControl?
    @ObservationIgnored private var epicUpdateCheckSkipped = false
    var canSkipEpicUpdateCheck = false

    func skipEpicUpdateCheck() {
        guard canSkipEpicUpdateCheck else { return }
        epicUpdateCheckSkipped = true
        canSkipEpicUpdateCheck = false
        epicUpdateCheckControl?.stop()
    }

    enum EpicLaunchUpdateAction: Equatable { case check, update, playInstalled }

    struct EpicUpdatePrompt {
        let title: String
        let status: EpicUpdateStatus
        let resume: (EpicLaunchUpdateAction) -> Void
    }
    var pendingEpicUpdate: EpicUpdatePrompt?

    func resolveEpicUpdate(_ action: EpicLaunchUpdateAction) {
        let prompt = pendingEpicUpdate
        pendingEpicUpdate = nil
        prompt?.resume(action)
    }

    /// Both Epic builds check before save sync and authentication. A choice resumes the same
    /// game and environment; choosing the installed version deliberately skips the check.
    private func epicPrepareToPlay(_ app: String, title: String, install: URL, platform: String, driveC: URL?,
                                   action: EpicLaunchUpdateAction,
                                   resume: @escaping (EpicLaunchUpdateAction) -> Void) async throws -> Bool {
        let store = epicStore
        busyStop = .cancelTask(label: L("Stop"))
        if action == .playInstalled {
            guard store.canPlayInstalled(app, install: install, platform: platform) else {
                throw HighballError.failed(L("This Epic installation needs an update or repair before it can start."))
            }
            return true
        }
        if action == .check {
            let canPlay = store.canPlayInstalled(app, install: install, platform: platform)
            if epicConnectivity.isOffline {
                if canPlay {
                    appendLog("\(title): offline, skipping the update check and cloud saves")
                    return true
                }
                pendingEpicUpdate = EpicUpdatePrompt(title: title, status: .unavailable(L("This Mac is offline. Connect to finish repairing this installation."), canPlayInstalled: false), resume: resume)
                return false
            }
            stage = L("Checking Epic for game updates")
            let control = LegendaryControl(grace: 0.25)
            epicUpdateCheckControl = control
            epicUpdateCheckSkipped = false
            canSkipEpicUpdateCheck = canPlay
            defer { epicUpdateCheckControl = nil; canSkipEpicUpdateCheck = false }
            let result = await withTaskCancellationHandler {
                await Task.detached { store.checkForUpdate(app, install: install, platform: platform, control: control) }.value
            } onCancel: { control.stop() }
            try checkStopped()
            if epicUpdateCheckSkipped {
                guard store.canPlayInstalled(app, install: install, platform: platform) else {
                    throw HighballError.failed(L("This Epic installation needs an update or repair before it can start."))
                }
                appendLog("\(title): update check skipped by the player")
                return true
            }
            if result == .current { return true }
            if case let .unavailable(why, _) = result { appendLog("\(title): update check failed (\(why))") }
            pendingEpicUpdate = EpicUpdatePrompt(title: title, status: result, resume: resume)
            return false
        }
        stage = String(format: L("Updating %@"), title)
        let control = LegendaryControl()
        epicInstallControl = control
        epicDownloadTotal = nil
        let start = Date()
        var finished = false
        defer {
            if let driveC { EpicSaves.recordInstall(app: app, driveC: driveC, start: start, end: Date(), finished: finished) }
            epicInstallControl = nil
            busyProgress = nil; transferRate = nil; transferSamples = []
        }
        try await withTaskCancellationHandler {
            try await Task.detached {
                try store.updateForLaunch(app, install: install, platform: platform, control: control) { [self] line in
                    Task { @MainActor in self.appendLog(line); self.reportEpicDownload(line) }
                }
            }.value
        } onCancel: { control.stop() }
        finished = true
        try checkStopped()
        return true
    }

    // renderer nil = the bottle's own renderer (the old hardcoded .dxvk default ignored it).
    /// `throughEpicLauncherStandIn`: a Rockstar game bought on Epic (its recipe requires the
    /// Rockstar launcher) starts through a stand-in named EpicGamesLauncher.exe placed in the
    /// game folder, because the Rockstar launcher accepts the Epic entitlement only while a
    /// process of that name exists (highball#93). The stand-in ships in the app bundle, built
    /// from spike/epic-stub; it starts the real executable with Legendary's arguments and lives
    /// as long as the game.
    func epicPlay(_ game: EpicStore.Game, in bottle: Bottle, renderer: Renderer? = nil, throughEpicLauncherStandIn: Bool = false,
                  updateAction: EpicLaunchUpdateAction = .check) {
        guard let engine = engine(for: bottle) else { return }
        if runningSessions.contains(where: { $0.title == game.app_title && $0.bottleName == bottle.name }) {
            fail(HighballError.failed(String(format: L("%@ is already running."), String(describing: game.app_title))))
            return
        }
        let folder = epicInstalls[game.app_name].map { URL(fileURLWithPath: $0, isDirectory: true) }
        runBusy(String(format: L("Starting %@"), game.app_title), done: .handedOff, stop: .killBottle(bottle, label: L("Stop"))) { [self] in
            let store = epicStore, app = game.app_name
            guard let folder else { throw HighballError.failed(L("This Epic game is no longer installed. Refresh the library and try again.")) }
            guard try await epicPrepareToPlay(app, title: game.app_title, install: folder, platform: "Windows", driveC: bottle.driveC,
                                             action: updateAction, resume: { [weak self] in
                self?.epicPlay(game, in: bottle, renderer: renderer, throughEpicLauncherStandIn: throughEpicLauncherStandIn, updateAction: $0)
            }) else { return }
            busyStop = .killBottle(bottle, label: L("Stop"))
            let offline = epicConnectivity.isOffline
            await removeMacMetadataFiles(from: folder, of: game.app_title)
            // Saves come down from Epic's cloud first, where the game keeps them there and the
            // player hasn't turned it off (EpicSaves). They go back up after the game only when
            // this check left the two sides safe to upload over.
            var uploadAfter = false
            if !offline, epicSignedIn, !epicCloudSavesOff.contains(app),
               await Task.detached(operation: { EpicSaves(store: store).supportsCloudSaves(app) }).value {
                stage = L("Bringing your saves down from Epic")
                uploadAfter = try await epicSync(game, install: folder, in: bottle, direction: .download, beforePlay: true)
            }
            try Task.checkCancellation()
            // A fresh single-use token, fetched off the main thread after the sync (which may
            // wait on a question) and right before launch.
            let info = try await Task.detached { try store.launchInfo(app, offline: offline) }.value
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            let box = LaunchOutcome()
            let log = logLine(box)
            var executable = info.executable, arguments = info.arguments
            if throughEpicLauncherStandIn {
                if let standIn = Self.placeEpicLauncherStandIn(in: info.executable.deletingLastPathComponent()) {
                    appendLog("\(game.app_title): Rockstar game bought on Epic, starting through the EpicGamesLauncher.exe stand-in")
                    executable = standIn
                    arguments = [info.executable.lastPathComponent] + info.arguments
                } else {
                    appendLog("\(game.app_title): this build has no EpicGamesLauncher.exe stand-in, the Rockstar launcher may not accept the Epic copy")
                }
            }
            // The variables this game's recipe scoped to it and the row's launch arguments, then the player's, on top
            // of Legendary's (GameDB.epicLaunchExtras).
            let extras = gameDB.epicLaunchExtras(app: game.app_name, title: game.app_title, settings: bottle.settings,
                                                 playerArguments: libraryLaunchArgs["epic:\(game.app_name)"] ?? [])
            let row = extras.row
            let gameEnvironment = extras.environment
            arguments += extras.arguments
            watchedLaunch(box) {
                try await runner.start(executable, arguments: arguments,
                                       renderer: renderer, extraEnvironment: info.environment.merging(gameEnvironment) { _, new in new },
                                       workingDirectory: info.workingDirectory, onOutput: log)
            }
            let markers = SessionWatch.markers(executable: info.executable)
            let handedOff = try await awaitHandoff(box, program: game.app_title, timeout: 360) {
                let processes = await Self.processList()
                box.processList = processes
                return SessionWatch.isAlive(markers: markers, ps: processes)
            } crashed: { result in
                let current = renderer ?? bottle.settings.renderer
                self.crashSuggestion = CrashSuggestion(program: game.app_title, bottleName: bottle.name,
                                                       renderer: Renderer.suggestion(after: current, d3dmetalAvailable: engine.rendererDir("d3dmetal") != nil, vkd3dAvailable: engine.rendererDir("vkd3d") != nil),
                                                       logPath: result.log.path, current: current, seconds: Int(result.duration),
                                                       alternateEngine: self.alternateEngine(for: bottle))
            }
            guard handedOff else { return }
            let session = GameSession(title: game.app_title, bottleName: bottle.name, appid: nil, markers: markers,
                                      renderer: (renderer ?? bottle.settings.renderer).rawValue, libraryID: "epic:\(game.app_name)",
                                      startNotice: row?.startNotice, startNoticeMinutes: row?.startNoticeMinutes)
            if uploadAfter {
                epicSessionEnds[session.id] = { [weak self] in
                    Task { @MainActor in _ = try? await self?.epicSync(game, install: folder, in: bottle, direction: .upload, beforePlay: false) }
                }
            }
            beginSession(session, processList: box.processList)
        }
    }

    // MARK: Epic cloud saves

    static let epicCloudSavesOffKey = "epicCloudSavesOff"
    /// Epic games the player turned cloud saves off for, by app name.
    var epicCloudSavesOff = Set(UserDefaults.standard.stringArray(forKey: epicCloudSavesOffKey) ?? []) {
        didSet { UserDefaults.standard.set(epicCloudSavesOff.sorted(), forKey: Self.epicCloudSavesOffKey) }
    }

    func epicSetCloudSaves(_ on: Bool, for app: String) {
        if on { epicCloudSavesOff.remove(app) } else { epicCloudSavesOff.insert(app) }
    }

    /// Counts the GOG and Epic syncs that worked, so a game page shows a new last-synced time
    /// as soon as one ends, also the upload after a session.
    var savesSynced = 0

    /// One Epic sync, asking the player when both sides changed (EpicSaves). Returns true when the
    /// saves end up in step, or when only the other direction has work left, so an upload after
    /// the game may follow; false when the player chose to decide later or the sync failed, so
    /// nothing goes up afterwards. A download that failed partway has the Mac's saves put back
    /// from their backup: before Play that throws, so the game never starts on them.
    @discardableResult
    private func epicSync(_ game: EpicStore.Game, install: URL, in bottle: Bottle?, direction: EpicSaves.Direction,
                          beforePlay: Bool) async throws -> Bool {
        let saves = EpicSaves(store: epicStore)
        let title = game.app_title, app = game.app_name, prefix = bottle?.url
        let log: @Sendable (String) -> Void = { line in Task { @MainActor in self.appendLog(line) } }
        let outcome = await Task.detached { saves.sync(app, install: install, prefix: prefix, direction: direction, onLine: log) }.value
        switch outcome {
        case .synced:
            savesSynced += 1
            return true
        case .left:
            appendLog(beforePlay ? "\(title): this Mac's saves are newer than Epic's cloud; they go up after you play"
                                 : "\(title): Epic's cloud has newer saves from elsewhere; they come down before you next play")
            return true
        case let .failed(why):
            appendLog("\(title): Epic cloud saves did not sync (\(why)); \(beforePlay ? "playing with this Mac's saves, which won't be uploaded afterwards" : "they stay on this Mac until the next sync")")
            return false
        case let .restored(why):
            try epicRestored(title, why: why, beforePlay: beforePlay)
            return false
        case let .conflict(firstSync):
            let choice: GOGSaveConflict.Choice = await withCheckedContinuation { continuation in
                if let pending = gogSaveConflict {
                    appendLog("\(pending.title): cloud saves left as they are this time (\(title) needed the question)")
                    resolveGOGSaveConflict(.skip)
                }
                gogSaveConflict = GOGSaveConflict(title: title, beforePlay: beforePlay, epic: true, firstSync: firstSync) { continuation.resume(returning: $0) }
            }
            let forced: EpicSaves.Direction
            switch choice {
            case .useCloud: forced = .forceDownload
            case .keepMac: forced = .forceUpload
            case .skip:
                appendLog("\(title): Epic cloud saves left as they are; \(beforePlay ? "this Mac's saves won't be uploaded after this session, and " : "")Highball asks again next time")
                return false
            }
            // The player picked a side: the backup of what it replaces is kept, never pruned.
            let again = await Task.detached { saves.sync(app, install: install, prefix: prefix, direction: forced, keepBackups: true, onLine: log) }.value
            switch again {
            case .synced:
                savesSynced += 1
                appendLog("\(title): \(choice == .useCloud ? "Epic's cloud saves replaced this Mac's, after a backup of them" : "Epic's cloud now has this Mac's saves as its newest")")
                return true
            case let .restored(why):
                try epicRestored(title, why: why, beforePlay: beforePlay)
                return false
            case let .failed(why):
                appendLog("\(title): Epic cloud saves did not sync (\(why))")
                return false
            case .left, .conflict:
                appendLog("\(title): Epic cloud saves did not sync")
                return false
            }
        }
    }

    /// A download that failed partway, with the Mac's saves put back: before Play it stops the
    /// launch, after the game the player hears about it.
    private func epicRestored(_ title: String, why: String, beforePlay: Bool) throws {
        let message = String(format: L("Highball couldn't bring %@'s saves down from Epic (%@), so it put this Mac's saves back as they were."), title, why)
        if beforePlay {
            throw HighballError.failed(message + " " + L("The game didn't start. Try again, or turn off Sync saves with Epic on the game's page to play with this Mac's saves."))
        }
        fail(HighballError.failed(message))
    }

    /// Copies the bundled EpicGamesLauncher.exe stand-in into the game folder when it is missing
    /// or differs, and returns its location. Nil when this build has none (a debug build without
    /// mingw) or the folder cannot be written.
    nonisolated static func placeEpicLauncherStandIn(in gameDir: URL) -> URL? {
        guard let bundled = Bundle.main.url(forResource: "EpicGamesLauncher", withExtension: "exe"),
              let data = try? Data(contentsOf: bundled) else { return nil }
        let target = gameDir.appending(path: "EpicGamesLauncher.exe")
        if let existing = try? Data(contentsOf: target), existing == data { return target }
        do { try data.write(to: target, options: .atomic) } catch { return nil }
        return target
    }

    // MARK: GOG

    var gogStore: GOGStore { GOGStore(paths: paths) }

    /// Signed-in state, what is installed (from disk, cheap) and the account's games (from GOG,
    /// cached per game in GOGStore, so a refresh is one or two library requests).
    func gogRefresh() {
        gogSignedIn = gogStore.isAuthenticated
        gogAccountName = gogSignedIn ? gogStore.username : nil
        gogSettings = GOGSettings.load(gogStore)
        refreshGOGInstalls()
        if !gogSignedIn || !gogGames.isEmpty { gogLibraryLoaded = true }
        guard !gogFetchInFlight else { return }
        gogFetchInFlight = true
        gogLoading = gogSignedIn && gogGames.isEmpty
        let signedIn = gogSignedIn
        let installedIDs = Set(gogInstalledByBottle.values.joined().map(\.id))
        let shown = gogGames
        Task.detached { [store = gogStore] in
            GOGComet(store: store).removeStaleTokens()
            // nil when GOG could not answer (offline, GOG down): the list shown, the one saved last
            // time, stays, as Epic's does, rather than shrinking to the installed games.
            let owned: [GOGStore.Game]? = signedIn ? (try? await store.ownedGames()) : []
            var games = owned ?? shown
            // A GOG game in an environment that the account list does not name still gets its
            // title, cover and database match.
            let known = Set(games.map(\.id))
            for id in installedIDs.subtracting(known).sorted() {
                if let game = store.game(id) { games.append(game) }
            }
            let found = games
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.gogFetchInFlight = false
                self.gogLoading = false
                self.gogLibraryLoaded = true
                guard found != self.gogGames else { return }
                self.gogGames = found
                self.rebuildLibrary()
                if owned != nil { self.saveLibraryCache() }
            }
        }
    }

    /// The disk half of `gogRefresh`: goggame-<id>.info files under each environment's install
    /// folders. Runs on every install-record change, like Steam's.
    private func refreshGOGInstalls() {
        defer { offerKeptGOGSaves() }
        let found = Dictionary(bottles.map { ($0.name, GOGStore.installedGames(driveC: $0.driveC)) }, uniquingKeysWith: { a, _ in a })
        let store = gogStore
        for game in found.values.joined() { store.adoptManifest(for: game) }
        Task { await refreshGOGMacInstalls() }
        guard found != gogInstalledByBottle else { return }
        let newIDs = Set(found.values.joined().map(\.id)).subtracting(gogGames.map(\.id))
        gogInstalledByBottle = found
        forgetProgramExecutables()
        rebuildLibrary()
        if !newIDs.isEmpty, !gogFetchInFlight { gogRefresh() }
    }

    @ObservationIgnored private var macScanGeneration = 0

    /// GOG Mac builds in the Mac games folder and the Applications folders, scanned off the main
    /// actor: /Applications holds every app on the Mac.
    /// What the scan found, also when a newer scan has started since and this one's result is
    /// not applied: an install reads its own game from it.
    @discardableResult
    private func refreshGOGMacInstalls() async -> [String: GOGStore.MacInstalledGame] {
        macScanGeneration += 1
        let generation = macScanGeneration
        let mac = await Task.detached { Dictionary(GOGStore.macInstalledGames().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }.value
        // Scans overlap (the install watcher fires many times during a download): an older one
        // landing last must not bring back a game moved to the Trash since.
        guard generation == macScanGeneration else { return mac }
        gogMacLibraryLoaded = true
        guard mac != gogMacInstalled else { return mac }
        gogMacInstalled = mac
        rebuildLibrary()
        return mac
    }

    /// The GOG tile a program added by hand plays as (LibraryIndex.gogCoveredPins), if any, with
    /// what the program runs. Read off the environment's saved pins, so a launch-time mode on
    /// `pin` does not hide it.
    private func gogItem(standingFor pin: Pin, in bottle: Bottle) -> (LibraryItem, LibraryIndex.CoveredPin)? {
        let id = "pin:\(bottle.name):\(pin.id.uuidString)"
        guard let covered = LibraryIndex.gogCoveredPins(bottles: [bottle], gogInstalledByBottle: gogInstalledByBottle)
            .first(where: { $0.pinItemID == id }),
              let item = libraryItems.first(where: { $0.id == covered.gogItemID }) else { return nil }
        return (item, covered)
    }

    /// A program added by hand that its GOG tile now stands for (LibraryIndex.gogCoveredPins)
    /// hands its settings, name and cover to that tile once (LibraryIndex.carryOver),
    /// so the pin's tile can leave the library without the game playing or looking different.
    private func carryOverGOGCoveredPins() {
        // Read from disk, not `gogSettings`: a rebuild can come before gogRefresh has loaded it,
        // and saving the empty default would wipe the player's GOG choices.
        var settings = GOGSettings.load(gogStore)
        let covered = LibraryIndex.gogCoveredPins(bottles: bottles, gogInstalledByBottle: gogInstalledByBottle, launchChoice: settings.launchChoice)
            .filter { $0.tilePlaysIt && !LibraryIndex.wasCarriedOver($0.pinItemID, in: settings.carriedOverPins) }
        guard !covered.isEmpty else { return }
        for line in LibraryIndex.carryOver(covered, paths: paths, settings: &settings) { appendLog(line) }
        settings.save(gogStore)
        gogSettings = settings
        let store = libraryStore
        libraryOverrides = store.rendererOverrides()
        libraryLaunchArgs = store.launchArguments()
        libraryDisplays = store.displayChoices()
        customNames = nameStore.names()
        hiddenItems = store.hiddenIDs()
        coverVersion += 1
    }

    /// The copy of a GOG game in an environment, read from disk.
    func gogInstalled(_ item: LibraryItem, in bottle: Bottle) -> GOGStore.InstalledGame? {
        guard let id = item.gogID else { return nil }
        return gogInstalledByBottle[bottle.name]?.first { $0.id == id }
    }

    /// Connects the account from the sign-in sheet, which stays open to show progress and says in
    /// place what went wrong. The first connect also downloads gogdl.
    func gogConnect(code: String) async throws {
        let store = gogStore
        do {
            try await store.ensureInstalled()
        } catch {
            appendLog("GOG: could not download gogdl: \(error.localizedDescription)")
            throw HighballError.failed(L("Highball could not download the small tool it uses to connect to GOG. Check your internet connection, then try again."))
        }
        try await Task.detached { try store.authenticate(code: code) }.value
        gogRefresh()
    }

    func gogSignOut() {
        gogStore.logout()
        gogGames = []
        saveLibraryCache()
        gogRefresh()
    }

    // MARK: The library as last seen

    /// Epic's and GOG's lists from the last refresh, kept on disk (library-cache.json) so the
    /// library is whole the moment Highball opens: asking legendary and GOG takes seconds (Epic's
    /// two calls about 6), and the refresh that follows only changes what changed. A store signed
    /// out since is not read back. Steam needs none: its lists are read off disk at once.
    private var libraryCacheFile: URL { paths.home.appending(path: "library-cache.json") }

    private struct LibraryCache: Codable {
        struct EpicGame: Codable {
            var appName: String, title: String, artworkWide: URL?, artworkTall: URL?
            /// Optional: a cache written before Mac listings were kept has none, and is read, not thrown away.
            var listsMac: Bool?
            var cloudSaves: Bool?
        }
        var epicOwned: [EpicGame] = []
        var epicInstalls: [String: String] = [:]
        var epicMacInstalls: [String: String] = [:]
        var gogGames: [GOGStore.Game] = []

        init(epicOwned: [EpicGame], epicInstalls: [String: String], epicMacInstalls: [String: String], gogGames: [GOGStore.Game]) {
            self.epicOwned = epicOwned; self.epicInstalls = epicInstalls; self.epicMacInstalls = epicMacInstalls; self.gogGames = gogGames
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            epicOwned = try c.decodeIfPresent([EpicGame].self, forKey: .epicOwned) ?? []
            epicInstalls = try c.decodeIfPresent([String: String].self, forKey: .epicInstalls) ?? [:]
            epicMacInstalls = try c.decodeIfPresent([String: String].self, forKey: .epicMacInstalls) ?? [:]
            gogGames = try c.decodeIfPresent([GOGStore.Game].self, forKey: .gogGames) ?? []
        }
    }

    private func loadLibraryCache() {
        guard epicOwned.isEmpty, gogGames.isEmpty,
              let cache = try? JSONDecoder().decode(LibraryCache.self, from: Data(contentsOf: libraryCacheFile)) else { return }
        if epicStore.isAuthenticated {
            epicOwned = cache.epicOwned.map {
                var game = EpicStore.Game(app_name: $0.appName, app_title: $0.title, artworkWide: $0.artworkWide, artworkTall: $0.artworkTall, listsMac: $0.listsMac ?? false)
                game.cloudSaves = $0.cloudSaves ?? false
                return game
            }
            epicInstalls = cache.epicInstalls
            epicMacInstalls = cache.epicMacInstalls
        }
        if gogStore.isAuthenticated { gogGames = cache.gogGames }
    }

    private func saveLibraryCache() {
        let cache = LibraryCache(
            epicOwned: epicOwned.map { .init(appName: $0.app_name, title: $0.app_title, artworkWide: $0.artworkWide, artworkTall: $0.artworkTall,
                                             listsMac: $0.listsMac, cloudSaves: $0.cloudSaves) },
            epicInstalls: epicInstalls, epicMacInstalls: epicMacInstalls, gogGames: gogGames)
        try? JSONEncoder().encode(cache).write(to: libraryCacheFile, options: .atomic)
    }

    /// The GOG download running now, for the strip's Stop and for quitting the app.
    @ObservationIgnored private var gogInstallControl: LegendaryControl?

    /// Downloads a GOG game into an environment with gogdl, then does what GOG's installer would
    /// have done (GOGStore.setupSteps).
    func gogInstall(_ item: LibraryItem, in bottle: Bottle) {
        guard let id = item.gogID else { return }
        runBusy(String(format: L("Installing %@"), item.title), expected: L("a large download; you can leave it running"),
                stop: .cancelTask(label: L("Stop")), cleanup: { [weak self] in self?.gogInstallControl = nil }) { [self] in
            let store = gogStore
            try await store.ensureInstalled()
            stage = L("Asking GOG about the download")
            let info = try await Task.detached { try store.info(id) }.value
            let language = GOGStore.language(for: info.languages)
            appendLog("\(item.title): GOG build \(info.buildID ?? "?"), language \(language), \(info.diskSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "size unknown") on disk")
            if !info.dependencies.isEmpty {
                stage = L("Fetching the Windows runtimes the game needs")
                let status = try? await Task.detached { try store.downloadRedists(info.dependencies) { line in Task { @MainActor in self.appendLog(line) } } }.value
                if status != 0 { appendLog("\(item.title): the shared Windows runtimes did not all download; the game may ask for them") }
            }
            stage = String(format: L("Downloading %@"), item.title)
            let downloadStart = Date()
            try await gogDownload(title: item.title, command: "gogdl download", completed: { store.downloadCompleted(id) }) { control, onLine in
                try store.install(id, into: bottle, language: language, control: control, onLine: onLine)
            }
            busyProgress = nil; transferRate = nil
            refreshGOGInstalls()
            if let game = gogInstalledByBottle[bottle.name]?.first(where: { $0.id == id }) {
                store.keepManifest(for: game)
                // The install's own files, so an uninstall leaves what the player adds (#652);
                // again after setup, which can write into the folder too.
                GOGStore.recordInstallFiles(for: game, downloadStarted: downloadStart)
                try await gogRunSetup(game, title: item.title, in: bottle, language: language)
                GOGStore.recordInstallFiles(for: game, downloadStarted: downloadStart)
            }
            await MainActor.run { self.gogRefresh() }
        }
    }

    /// Downloads a GOG game's Mac build into the Mac games folder (GOGMac): no environment, no
    /// runtimes, no setup to run. The Windows install, if any, stays as it is.
    func gogInstallMac(_ item: LibraryItem) {
        guard let id = item.gogID else { return }
        runBusy(String(format: L("Installing the Mac version of %@"), item.title), expected: L("a large download; you can leave it running"),
                stop: .cancelTask(label: L("Stop")), cleanup: { [weak self] in self?.gogInstallControl = nil }) { [self] in
            let store = gogStore
            try await store.ensureInstalled()
            stage = L("Asking GOG about the download")
            let info = try await Task.detached { try store.info(id, platform: "osx") }.value
            let language = GOGStore.language(for: info.languages)
            appendLog("\(item.title): GOG Mac build \(info.buildID ?? "?"), language \(language), \(info.diskSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "size unknown") on disk")
            stage = String(format: L("Downloading %@"), item.title)
            try await gogDownload(title: item.title, command: "gogdl download --platform osx", completed: { store.downloadCompleted(id) }) { control, onLine in
                try store.installMac(id, language: language, control: control, onLine: onLine)
            }
            busyProgress = nil; transferRate = nil
            guard let game = await refreshGOGMacInstalls()[id] else {
                throw HighballError.failed(L("The download finished, but Highball could not find the Mac version in it."))
            }
            appendLog("\(item.title): Mac version installed in \(game.folder.path), built for \(game.arch)")
        }
    }

    /// Mac builds running now, by library id: their process, for the achievement card's
    /// placement and so Play cannot start a second copy.
    var macGameProcesses: [String: Process] = [:] {
        didSet { writeRunningGames() }
    }

    /// Whether a game runs now, either build: changing or removing a build then would pull its
    /// files from under it.
    func isRunningNow(_ item: LibraryItem) -> Bool {
        macGameProcesses[item.id] != nil || runningSessions.contains { $0.libraryID == item.id }
    }

    /// True when a change to the game's builds may go ahead; otherwise says why.
    private func refuseWhileRunning(_ item: LibraryItem) -> Bool {
        guard isRunningNow(item) else { return true }
        fail(HighballError.failed(String(format: L("Quit %@ first: it is running."), item.title)))
        return false
    }

    /// Play on Mac would do nothing: the game runs already, or a GOG or Epic Mac build would wait
    /// on the progress strip another task holds (its start runs there).
    func macPlayUnavailable(_ item: LibraryItem) -> Bool {
        isRunningNow(item) || ((item.source == .gog || item.source == .epic) && busy)
    }

    /// Plays a GOG game's Mac build as the Windows one plays: saves down from GOG's cloud first
    /// (GOG's Mac locations, GOGSaves.macLocations), comet beside it for achievements and the
    /// unlock card, and saves back up once it quits. The app runs as itself, no Wine; Highball
    /// starts its executable, with the play task's arguments and working folder as Galaxy passes
    /// them, so it knows when it has quit.
    func gogPlayMac(_ item: LibraryItem) {
        guard let id = item.gogID, let mac = gogMacInstalled[id], let app = mac.app,
              let executable = Bundle(url: app)?.executableURL else {
            fail(HighballError.failed(String(format: L("Highball could not find the Mac version of %@ to open."), item.title)))
            return
        }
        // The entry stays until the game has ended (watchMacGame), a launcher's hand-over included.
        if macGameProcesses[item.id] != nil {
            fail(HighballError.failed(String(format: L("%@ is already running."), String(describing: item.title))))
            return
        }
        // Nor beside the Windows build's session: one build at a time.
        if runningSessions.contains(where: { $0.libraryID == item.id }) {
            fail(HighballError.failed(String(format: L("%@ is running as its Windows version. Quit it first."), item.title)))
            return
        }
        let game = mac.asInstalledGame
        let store = gogStore
        let useComet = gogSignedIn && gogSettings.cometOff[id] == nil
        let useSaves = gogSignedIn && !gogSettings.cloudSavesOff.contains(id)
        runBusy(String(format: L("Starting %@"), item.title), done: .handedOff) { [self] in
            let saveFolders = useSaves ? await gogMacSaveLocations(game) : []
            for (location, folder) in saveFolders {
                stage = L("Bringing your saves down from GOG")
                try await gogSync(game, title: item.title, location: location, folder: folder, direction: .download, beforePlay: true)
            }
            try Task.checkCancellation()

            var comet: Process?
            let cometLog = paths.logs.appending(path: "\(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: ""))-comet-\(id).log")
            if useComet {
                stage = L("Starting comet for achievements")
                comet = await gogStartComet(for: game, in: nil, log: cometLog)
                if let comet { watchAchievements(of: game, item: item, bottleName: "", comet: comet, log: cometLog) }
            }

            let process = Process()
            process.executableURL = executable
            let task = game.launchTask(), launch = task.flatMap { GOGStore.launch($0, in: game) }
            process.arguments = launch?.arguments ?? []
            process.currentDirectoryURL = (task?.workingDir ?? "").isEmpty ? app.deletingLastPathComponent() : launch?.workingDirectory
            do { try process.run() } catch {
                GOGComet(store: store).stop(comet)
                throw HighballError.failed(String(format: L("The Mac version of %@ did not start: %@"), item.title, error.localizedDescription))
            }
            macGameProcesses[item.id] = process
            macLaunchedAt[item.id] = Date()
            recordPlay(item)
            appendLog("\(item.title): the Mac version is running\(comet != nil ? ", with comet for achievements" : "")")
            watchMacGame(process, item: item, game: game, comet: comet, cometLog: cometLog, saveFolders: saveFolders)
        }
    }

    /// Once the Mac build quits: comet stops, and the saves go back up. The process Highball
    /// started may be a launcher that hands over to the game and exits at once, so the game ends
    /// only once nothing runs from its folder any more (MacGameWatch), as a Windows session
    /// ends only once none of its programs runs.
    private func watchMacGame(_ process: Process, item: LibraryItem, game: GOGStore.InstalledGame, comet: Process?,
                              cometLog: URL, saveFolders: [(GOGSaves.Location, URL)]) {
        let store = gogStore
        let folder = game.folder
        Task.detached { [weak self] in
            if await Self.macGameEnd(of: process, watching: folder) {
                await self?.appendLog("\(item.title): the Mac version handed over to another app, which has now quit too")
            }
            GOGComet(store: store).stop(comet)
            await self?.macGameEnded(item: item, game: game, cometRan: comet != nil, cometLog: cometLog, saveFolders: saveFolders)
        }
    }

    /// Waits until a Mac game Highball started has ended: its process has quit (awaited, holding
    /// no thread for the session), and no app from its folder runs any more
    /// (MacGameWatch.waitForHandover). Only apps a player sees count: a crash reporter or helper
    /// left behind would keep the game running, comet up and its saves unsynced until Highball
    /// quits. Whether the game handed over to another app.
    nonisolated private static func macGameEnd(of process: Process, watching folder: URL?) async -> Bool {
        let started = Date()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let once = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = { if once.withLock({ let first = !$0; $0 = true; return first }) { done.resume() } }
            process.terminationHandler = { _ in finish() }
            if !process.isRunning { finish() }   // quit before the handler was set
        }
        guard let folder else { return false }
        return await MacGameWatch.waitForHandover(from: folder, ranFor: Date().timeIntervalSince(started)) { folder in
            MacGameWatch.processes(runningFrom: folder).filter { NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular }
        }
    }

    private func macGameEnded(item: LibraryItem, game: GOGStore.InstalledGame, cometRan: Bool, cometLog: URL,
                              saveFolders: [(GOGSaves.Location, URL)]) async {
        macGameProcesses[item.id] = nil
        if cometRan, !GOGComet.gameConnected(log: cometLog) {
            appendLog("\(item.title): the Mac version never reached comet, so no achievements this time")
        }
        for (location, folder) in saveFolders {
            try? await gogSync(game, title: item.title, location: location, folder: folder, direction: .upload, beforePlay: false)
        }
    }

    /// Whether Steam Cloud keeps each owned Steam game's saves (OwnedSteamGame.steamCloud), for the
    /// games an environment's Steam has listed; a game not here is one Highball cannot say about.
    var steamCloudByAppID: [Int: Bool] = [:]

    /// How GOG syncs each GOG game's saves (GOGSaves.CloudSetup), asked once a session per game.
    @ObservationIgnored private var gogCloudSetups: [String: GOGSaves.CloudSetup] = [:]

    /// Why gogCloudSetup has no answer for a game: not found in its environment, no client id
    /// (GOG keeps no cloud saves for it), or GOG did not answer.
    enum GOGCloudMiss: Error { case notFound, noClientID, unreachable }
    @ObservationIgnored private var gogCloudMisses: [String: GOGCloudMiss] = [:]

    /// Why the last gogCloudSetup for the game came back empty; nil once it has an answer.
    func gogCloudMiss(for item: LibraryItem) -> GOGCloudMiss? { item.gogID.flatMap { gogCloudMisses[$0] } }

    /// How an installed GOG game's saves sync, for its page; nil when there is no answer (gogCloudMiss says why).
    func gogCloudSetup(for item: LibraryItem) async -> GOGSaves.CloudSetup? {
        guard let id = item.gogID else { return nil }
        if let known = gogCloudSetups[id] { return known }
        let windows = bottles.first { $0.name == item.bottleName }.flatMap { gogInstalled(item, in: $0) }
        guard let game = windows ?? gogMacInstalled[id]?.asInstalledGame else {
            gogCloudMisses[id] = .notFound
            return nil
        }
        let saves = GOGSaves(store: gogStore)
        let answer = await Task.detached { () -> Result<GOGSaves.CloudSetup, GOGCloudMiss> in
            do {
                guard let client = try saves.lookUpClientID(for: game) else { return .failure(.noClientID) }
                return .success(try saves.cloudSetup(clientID: client))
            } catch { return .failure(.unreachable) }
        }.value
        switch answer {
        case .success(let setup): gogCloudSetups[id] = setup; gogCloudMisses[id] = nil; return setup
        case .failure(let miss): gogCloudMisses[id] = miss; return nil
        }
    }

    /// The Mac build's cloud-save folders, empty when it has none or GOG cannot say.
    private func gogMacSaveLocations(_ game: GOGStore.InstalledGame) async -> [(GOGSaves.Location, URL)] {
        let saves = GOGSaves(store: gogStore)
        let locations = await Task.detached { () -> [GOGSaves.Location]? in
            guard let client = saves.clientID(for: game) else { return nil }
            return (try? saves.macLocations(clientID: client)) ?? nil
        }.value
        return (locations ?? []).compactMap { location in
            guard let folder = GOGSaves.resolveMac(location.template, installFolder: game.folder, gameID: game.id) else {
                appendLog("\(game.title): cloud saves at \(location.template) have no folder on this Mac, skipping that one")
                return nil
            }
            appendLog("\(game.title): cloud saves for the Mac version in \(folder.path)")
            return (location, folder)
        }
    }

    /// A GOG Mac build the player asked to move to the Trash: asked first, with what goes.
    var pendingGOGMacTrash: LibraryItem?

    /// What the Trash takes for a GOG game's Mac build, as the scan worked it out
    /// (GOGStore.macTrashTarget). Nil when there is none, or when it would be a folder holding
    /// other apps or another game's.
    func gogMacTrashTarget(for item: LibraryItem) -> URL? {
        item.gogID.flatMap { gogMacInstalled[$0]?.trashTarget }
    }

    /// Moves a GOG game's Mac build to the Trash, where it can still be put back. Only once the
    /// player said yes (pendingGOGMacTrash), and never while it runs.
    func gogTrashMac(_ item: LibraryItem) {
        guard refuseWhileRunning(item), let target = gogMacTrashTarget(for: item) else { return }
        NSWorkspace.shared.recycle([target]) { [weak self] _, error in
            Task { @MainActor in
                if let error { self?.appendLog("\(item.title): could not move the Mac version to the Trash: \(error.localizedDescription)") }
                await self?.refreshGOGMacInstalls()
            }
        }
    }

    /// Updates a game gogdl installed to GOG's newest build, then runs its setup again.
    func gogUpdate(_ item: LibraryItem) {
        guard let bottleName = item.bottleName, let bottle = bottles.first(where: { $0.name == bottleName }),
              let game = gogInstalled(item, in: bottle) else { return }
        runBusy(String(format: L("Updating %@"), item.title), expected: L("a large download; you can leave it running"),
                stop: .cancelTask(label: L("Stop")), cleanup: { [weak self] in self?.gogInstallControl = nil }) { [self] in
            let store = gogStore
            // What changes in the game's folder while the update and its setup run is the patch's,
            // not saves (GOGStore.InstallHistory).
            let start = Date()
            defer { GOGStore.recordUpdate(for: game, driveC: bottle.driveC, start: start, end: Date()) }
            try await store.ensureInstalled()
            let info = try await Task.detached { try store.info(game.id) }.value
            let language = GOGStore.language(for: info.languages)
            try await gogDownload(title: item.title, command: "gogdl update", completed: { true }) { control, onLine in
                try store.update(game, language: language, control: control, onLine: onLine)
            }
            busyProgress = nil; transferRate = nil
            store.keepManifest(for: game)
            GOGStore.recordUpdatedFiles(for: game, updateStarted: start)
            refreshGOGInstalls()
            if let fresh = gogInstalledByBottle[bottle.name]?.first(where: { $0.id == game.id }) {
                try await gogRunSetup(fresh, title: item.title, in: bottle, language: language)
                GOGStore.recordUpdatedFiles(for: fresh, updateStarted: start)
            }
        }
    }

    /// One gogdl transfer (an install or an update) under the strip: progress and rate, Stop, and
    /// the stall watchdog. gogdl's downloads sometimes stall with the connection still open; a
    /// transfer with no progress for two minutes is stopped and resumed where it was, up to five
    /// times, so a stall never needs the player.
    private func gogDownload(title: String, command: String, completed: @escaping @Sendable () -> Bool,
                             run: @escaping @Sendable (LegendaryControl, @escaping @Sendable (String) -> Void) throws -> Int32) async throws {
        for attempt in 1...5 {
            let control = LegendaryControl()
            gogInstallControl = control
            let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
            // Signs of life: bytes written going up, or any line that is not a progress line (gogdl
            // checks files for a long time before a resume or an update). A progress line alone
            // proves nothing: gogdl keeps printing one each second through a stall.
            let lastProgress = OSAllocatedUnfairLock(initialState: (at: Date(), written: Int64(-1)))
            let stalled = OSAllocatedUnfairLock(initialState: false)
            let watchdog = Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    if Date().timeIntervalSince(lastProgress.withLock { $0.at }) > 120 {
                        stalled.withLock { $0 = true }
                        control.stop()
                        return
                    }
                }
            }
            let status = try await withTaskCancellationHandler {
                try await Task.detached {
                    try run(control) { line in
                        if let why = GOGStore.installFailure(line) { failure.withLock { if $0 == nil { $0 = why } } }
                        let progress = GOGStore.progress(inGogdlLine: line)
                        lastProgress.withLock { last in
                            if let p = progress {
                                if p.written > last.written { last = (Date(), p.written) }
                            } else if !line.contains("[PROGRESS]") {
                                last.at = Date()
                            }
                        }
                        Task { @MainActor in
                            if progress == nil, !line.contains("[PROGRESS]") { self.appendLog(line) }
                            if let p = progress, self.busy { self.recordTransfer(received: p.written, total: p.total > 0 ? p.total : nil) }
                        }
                    }
                }.value
            } onCancel: { control.stop() }
            watchdog.cancel()
            try Task.checkCancellation()
            if stalled.withLock({ $0 }), attempt < 5 {
                appendLog("\(title): the download stalled for two minutes, resuming it (attempt \(attempt + 1) of 5)")
                try await Task.sleep(for: .seconds(12))   // the stopped gogdl lets go of its files
                continue
            }
            if let why = failure.withLock({ $0 }) { throw HighballError.failed(why) }
            guard status == 0, completed() else {
                throw HighballError.processFailed(command: command, status: status == 0 ? 1 : status,
                                                  output: "the download did not finish; press the button again to resume it")
            }
            return
        }
    }

    /// Quitting the app stops a GOG download the way Stop does; gogdl resumes it next time.
    func stopGOGInstall() { gogInstallControl?.stop() }

    /// Runs what GOG's installer would have: the Windows runtimes the game lists, then its install
    /// scripts. A step that fails is logged and the next one runs; nothing here stops the game
    /// from being played, which is how Galaxy behaves when a runtime is already newer.
    private func gogRunSetup(_ game: GOGStore.InstalledGame, title: String, in bottle: Bottle, language: String) async throws {
        guard let engine = engine(for: bottle) else { return }
        var ran = 0
        try await gogStore.runSetup(game, language: language, runner: WineRunner(paths: paths, engine: engine, bottle: bottle),
                                    onStep: { n, total, label in
                                        ran = total
                                        self.stage = String(format: L("Setting up %@: %@ (%d of %d)"), title, label, n, total)
                                    },
                                    onLine: { line in Task { @MainActor in self.appendLog(line) } },
                                    onFailure: { label, code in
                                        self.appendLog("\(title): \(label) ended with code \(code); carrying on (a newer copy is often already there)")
                                    })
        if ran > 0 { appendLog("\(title): GOG setup done (\(ran) step\(ran == 1 ? "" : "s"))") }
    }

    /// Plays a GOG game: its setup if this build has not had it here, saves down from GOG's cloud,
    /// comet beside it for achievements, then the game's own launch task. Saves go back up and
    /// comet stops when the session ends.
    ///
    /// comet never costs a launch: one that cannot start is skipped, and a game that crashes at
    /// once with comet running starts again straight away without it. When that second start
    /// works, the game is remembered as one that runs without comet (its page says so and can
    /// turn it back on); when it crashes too, comet was not the cause and nothing is remembered.
    /// `pin` is a program added by hand that plays as this game (LibraryIndex.CoveredPin): its own
    /// task and arguments run instead of the ones the game's page picks.
    func gogPlay(_ item: LibraryItem, in bottle: Bottle, renderer: Renderer? = nil, as pin: LibraryIndex.CoveredPin? = nil,
                 retryingWithoutComet: Bool = false) {
        guard let engine = engine(for: bottle), let game = gogInstalled(item, in: bottle) else {
            fail(HighballError.failed(String(format: L("%@ is not installed in %@."), String(describing: item.title), String(describing: bottle.name))))
            return
        }
        if runningSessions.contains(where: { $0.libraryID == item.id && $0.bottleName == bottle.name }) {
            fail(HighballError.failed(String(format: L("%@ is already running."), String(describing: item.title))))
            return
        }
        guard let task = pin?.task ?? game.launchTask(choice: gogSettings.launchChoice[game.id]), let launch = GOGStore.launch(task, in: game) else {
            fail(HighballError.failed(String(format: L("%@'s GOG files name no program to run. Show the game's folder and add its .exe as a program instead."), String(describing: item.title))))
            return
        }
        let store = gogStore
        let settings = gogSettings
        let extraArguments = pin?.extraArguments ?? launchArguments(for: item)   // the page's Launch arguments, after the task's own
        let syncs = pin?.syncsLikeTheGame ?? true   // a pinned tool runs without saves and comet
        let useComet = syncs && !retryingWithoutComet && gogSignedIn && settings.cometOff[game.id] == nil
        let useSaves = syncs && gogSignedIn && !settings.cloudSavesOff.contains(game.id)
        runBusy(String(format: L("Starting %@"), item.title), done: .handedOff, stop: .killBottle(bottle, label: L("Stop"))) { [self] in
            await removeMacMetadataFiles(from: game.folder, of: item.title)
            if store.hasManifest(game), !GOGStore.setupDone(for: game, driveC: bottle.driveC) {
                let info = try? await Task.detached { try store.info(game.id) }.value
                try await gogRunSetup(game, title: item.title, in: bottle, language: GOGStore.language(for: info?.languages ?? []))
            }
            let saveFolders = useSaves ? (await gogSaveLocations(game, in: bottle) ?? []) : []
            for (location, folder) in saveFolders {
                stage = L("Bringing your saves down from GOG")
                try await gogSync(game, title: item.title, location: location, folder: folder, direction: .download, beforePlay: true)
            }
            // Stop during the steps before the game (setup, saves) ends the launch there: the
            // strip already reads "Stopped", so nothing may start after it.
            try Task.checkCancellation()

            var comet: Process?
            let cometLog = paths.logs.appending(path: "\(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: ""))-comet-\(game.id).log")
            if useComet {
                stage = L("Starting comet for achievements")
                comet = await gogStartComet(for: game, in: (bottle, engine), log: cometLog)
                if let comet { watchAchievements(of: game, item: item, bottleName: bottle.name, comet: comet, log: cometLog) }
            }
            if Task.isCancelled {
                GOGComet(store: store).stop(comet)
                throw CancellationError()
            }

            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            let box = LaunchOutcome()
            let log = logLine(box)
            let row = gameDB.entry(for: item)
            let gameEnvironment = bottle.settings.environment(forGame: row?.id)
            // A GOG program started in Programs skips Play's availability and licence checks.
            let renderer = pin == nil ? renderer : renderer?.ifAvailable(in: engine, for: item.title) { appendLog($0) }
            watchedLaunch(box) {
                try await runner.start(launch.executable, arguments: launch.arguments + extraArguments, renderer: renderer,
                                       extraEnvironment: gameEnvironment, workingDirectory: launch.workingDirectory, onOutput: log)
            }
            // Every program in the game's folder: a launcher task hands over to another .exe and exits.
            let markers = await Task.detached { game.sessionMarkers(launching: launch.executable) }.value
            var crashedWithComet = false
            let handedOff: Bool
            do {
                handedOff = try await awaitHandoff(box, program: item.title, timeout: 360) {
                    let processes = await Self.processList()
                    box.processList = processes
                    // This environment's processes only: a same-named program elsewhere is not this game.
                    let prefix = bottle.url
                    return await Task.detached { !SessionWatch.pids(ofPrefix: prefix, markers: markers).isEmpty }.value
                } crashed: { result in
                    if comet != nil {
                        crashedWithComet = true
                        return
                    }
                    let current = renderer ?? bottle.settings.renderer
                    self.crashSuggestion = CrashSuggestion(program: item.title, bottleName: bottle.name,
                                                           renderer: Renderer.suggestion(after: current, d3dmetalAvailable: engine.rendererDir("d3dmetal") != nil, vkd3dAvailable: engine.rendererDir("vkd3d") != nil),
                                                           logPath: result.log.path, current: current, seconds: Int(result.duration),
                                                           alternateEngine: self.alternateEngine(for: bottle))
                }
            } catch {
                // Never started, failed to start, or Stop: comet must not outlive the launch
                // (it would hold port 9977 and its copy of the tokens).
                GOGComet(store: store).stop(comet)
                throw error
            }
            guard handedOff else {
                GOGComet(store: store).stop(comet)
                if crashedWithComet {
                    appendLog("\(item.title) closed right away with comet running; starting it again without comet")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, let fresh = self.bottles.first(where: { $0.name == bottle.name }) else { return }
                        self.gogPlay(item, in: fresh, renderer: renderer, as: pin, retryingWithoutComet: true)
                    }
                }
                return
            }
            if retryingWithoutComet, gogSettings.cometOff[game.id] == nil, gogSignedIn {
                gogSettings.cometOff[game.id] = GOGSettings.crashedWithComet
                gogSettings.save(store)
                appendLog("\(item.title) runs without comet from now on (it closed at once with it); its page can turn comet back on")
            }
            if comet != nil, !GOGComet.isListening(log: cometLog) {
                appendLog("\(item.title): comet did not come up (its log is \(cometLog.lastPathComponent)); the game runs without achievements this time")
            }
            let session = GameSession(title: item.title, bottleName: bottle.name, appid: nil, markers: markers,
                                      renderer: (renderer ?? bottle.settings.renderer).rawValue, libraryID: item.id,
                                      startNotice: row?.startNotice, startNoticeMinutes: row?.startNoticeMinutes)
            sessionEndActions[session.id] = { [weak self] _ in
                GOGComet(store: store).stop(comet)
                guard let self, !saveFolders.isEmpty else { return }
                Task { @MainActor in
                    for (location, folder) in saveFolders {
                        _ = try? await self.gogSync(game, title: item.title, location: location, folder: folder, direction: .upload,
                                                    beforePlay: false)
                    }
                }
            }
            beginSession(session, processList: box.processList)
        }
    }

    /// comet up and listening, or nil: never an error. For a Windows build, the placeholder service
    /// it needs is set up once per environment; a Mac build (`environment` nil) needs none.
    private func gogStartComet(for game: GOGStore.InstalledGame, in environment: (bottle: Bottle, engine: InstalledEngine)?,
                               log: URL) async -> Process? {
        let store = gogStore
        let comet = GOGComet(store: store)
        do {
            let tools = try await store.ensureComet()
            if let environment,
               try await GOGComet.installService(from: tools.service, runner: WineRunner(paths: paths, engine: environment.engine, bottle: environment.bottle)) {
                appendLog("\(environment.bottle.name): registered the GalaxyCommunication placeholder comet uses")
            }
            // Only when no game of ours uses a comet: a Windows GOG session leaves an end action, a
            // Mac one its entry in macGameProcesses until it has ended, a hand-over included.
            let noOtherGame = sessionEndActions.isEmpty && macGameProcesses.isEmpty
            let process = try await Task.detached {
                if noOtherGame { comet.stopStrays() }
                return try comet.start(log: log)
            }.value
            for _ in 0..<20 where !GOGComet.isListening(log: log) && process.isRunning {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard process.isRunning else {
                appendLog("\(game.title): comet exited at start (log \(log.lastPathComponent)); playing without achievements")
                comet.stop(nil)
                return nil
            }
            appendLog("\(game.title): comet is running for achievements and stats")
            return process
        } catch {
            appendLog("\(game.title): comet could not start (\(error.localizedDescription)); playing without achievements")
            comet.stop(nil)
            return nil
        }
    }

    /// A pop-up for each achievement comet unlocks, for as long as that comet runs: its log says
    /// which, its database says the rest. Ends by itself once comet has stopped, whichever way
    /// the launch ended.
    private func watchAchievements(of game: GOGStore.InstalledGame, item: LibraryItem, bottleName: String, comet: Process, log: URL) {
        let store = gogStore
        Task.detached { [weak self] in
            let reader = GOGAchievements.LogReader(log: log)
            var clientID: String??
            var shown: Set<String> = []
            while true {
                let running = comet.isRunning   // read before the log, so the last lines are never missed
                let unlocks = reader.newUnlocks().filter { shown.insert($0.key).inserted }
                if !unlocks.isEmpty {
                    if clientID == nil { clientID = GOGSaves(store: store).clientID(for: game) }
                    let database = clientID.flatMap { $0 }.flatMap { GOGComet(store: store).achievementDatabase(clientID: $0) }
                    for unlock in unlocks {
                        let achievement = GOGAchievements.details(key: unlock.key, name: unlock.name, database: database)
                        await self?.achievementUnlocked(achievement, item: item, bottleName: bottleName)
                    }
                }
                if !running { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func achievementUnlocked(_ achievement: GOGAchievement, item: LibraryItem, bottleName: String) {
        appendLog("\(item.title): achievement unlocked, “\(achievement.name)”")
        guard AchievementToast.isEnabled else { return }
        // The game's window, so the card lands on it: windowed, full screen or borderless.
        let session = runningSessions.first { $0.libraryID == item.id && $0.bottleName == bottleName }
        let prefix = bottles.first { $0.name == bottleName }?.url
        let macPID = macGameProcesses[item.id].flatMap { $0.isRunning ? $0.processIdentifier : nil }
        Task {
            var window: CGRect?
            if let macPID {
                window = await Task.detached { Self.largestWindow(of: [macPID]) }.value
            } else if let session, let prefix {
                window = await Task.detached { Self.largestWindow(of: SessionWatch.pids(ofPrefix: prefix, markers: session.markers)) }.value
            }
            AchievementToast.shared.show(achievement, gameWindow: window)
        }
    }

    /// The biggest ordinary window on screen among these processes, in CGWindowList's coordinates.
    nonisolated private static func largestWindow(of pids: [pid_t]) -> CGRect? {
        guard !pids.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let wanted = Set(pids)
        return windows.compactMap { info -> CGRect? in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, wanted.contains(pid),
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: bounds)
        }.max { $0.width * $0.height < $1.width * $1.height }
    }

    /// Settings' Preview: the pop-up as a game would show it.
    func previewAchievementPopup() {
        var sample = GOGAchievement(key: "HIGHBALL_PREVIEW", name: L("First Steps"))
        sample.description = L("This is how an achievement shows up while you play.")
        sample.rarity = 31
        sample.rarityLevel = "Common"
        AchievementToast.shared.show(sample)
    }

    // MARK: Sizes

    /// What the store said a download takes, by item id and platform, kept on disk for a week
    /// (download-sizes.json): asking gogdl or legendary takes seconds, and a page opened again
    /// shows the size at once.
    private var downloadEstimates: [String: DownloadEstimate] = [:]
    private var downloadEstimatesFetched: [String: Date] = [:]
    private var downloadEstimatesLoaded = false
    private var downloadSizesFile: URL { paths.home.appending(path: "download-sizes.json") }
    private struct SavedEstimate: Codable { var download: Int64?; var disk: Int64?; var fetched: Date }

    private func loadDownloadEstimates() {
        guard !downloadEstimatesLoaded else { return }
        downloadEstimatesLoaded = true
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let saved = (try? decoder.decode([String: SavedEstimate].self, from: Data(contentsOf: downloadSizesFile))) ?? [:]
        let fresh = Date().addingTimeInterval(-7 * 86_400)
        for (key, value) in saved where value.fetched > fresh {
            downloadEstimates[key] = DownloadEstimate(download: value.download, disk: value.disk)
            downloadEstimatesFetched[key] = value.fetched
        }
    }

    private func saveDownloadEstimates() {
        let saved = Dictionary(uniqueKeysWithValues: downloadEstimates.map { key, value in
            (key, SavedEstimate(download: value.download, disk: value.disk, fetched: downloadEstimatesFetched[key] ?? Date()))
        })
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        try? encoder.encode(saved).write(to: downloadSizesFile, options: .atomic)
    }

    /// The download and installed size of a game's Windows or Mac build before it is installed:
    /// GOG's and Epic's tools ask the store, Steam's comes from its client's data on the Mac.
    /// nil when there is no saying (signed out, offline, no such build, Steam not set up).
    func downloadEstimate(for item: LibraryItem, mac: Bool, refresh: Bool = false) async -> DownloadEstimate? {
        let key = Self.estimateKey(item, mac: mac)
        loadDownloadEstimates()
        if !refresh, let cached = downloadEstimates[key] { return cached }
        let estimate: DownloadEstimate?
        switch item.source {
        case .gog:
            guard let id = item.gogID else { return nil }
            let store = gogStore
            estimate = await Task.detached {
                (try? store.info(id, platform: mac ? "osx" : "windows")).map { DownloadEstimate(download: $0.downloadSize, disk: $0.diskSize) }
            }.value
        case .epic:
            guard let app = item.epicAppName else { return nil }
            let store = epicStore
            estimate = await Task.detached { try? store.downloadEstimate(app, platform: mac ? "Mac" : "Windows") }.value
        case .steam:
            // Steam's own data in the environment's client: no request, no Steam window.
            guard let appID = item.steamAppID,
                  let root = (bottles.first { $0.name == item.bottleName } ?? defaultBottle).flatMap(SteamLibrary.steamRoot(of:)) else { return nil }
            estimate = await Task.detached { () -> DownloadEstimate? in
                guard let app = (try? SteamAppInfo.read(steamRoot: root, only: [appID]))?[appID] else { return nil }
                return SteamDownloadSize.estimate(appID: appID, app: app, packages: SteamPackageInfo.read(steamRoot: root), mac: mac)
            }.value
        default:
            return nil
        }
        // An answer with neither size (GOG's info without them) says nothing: never kept as the size.
        let answer = estimate.flatMap { $0.download != nil || $0.disk != nil ? $0 : nil }
        if let answer { downloadEstimates[key] = answer; downloadEstimatesFetched[key] = Date(); saveDownloadEstimates() }
        return answer ?? (refresh ? downloadEstimates[key] : nil)
    }

    private static func estimateKey(_ item: LibraryItem, mac: Bool) -> String { "\(item.id)|\(mac ? "mac" : "windows")" }

    /// The size saved from an earlier check, at once, with no store asked.
    func savedEstimate(for item: LibraryItem, mac: Bool) -> DownloadEstimate? {
        loadDownloadEstimates()
        return downloadEstimates[Self.estimateKey(item, mac: mac)]
    }

    /// A saved size older than a day: worth a quiet second look when its page opens (an update
    /// can change it).
    func estimateIsStale(for item: LibraryItem, mac: Bool) -> Bool {
        (downloadEstimatesFetched[Self.estimateKey(item, mac: mac)] ?? .distantPast) < Date().addingTimeInterval(-86_400)
    }

    /// A native Mac version the store offers: Steam's (MacSteamBuild), or one GOG or Epic lists.
    func offersMacVersion(_ item: LibraryItem) -> Bool {
        item.installedOnMac || (item.source == .steam ? macSteamBuild(for: item) != nil : macListed(item))
    }

    /// GOG or Epic lists a Mac version and the database row does not say otherwise (StoreMacBuild).
    func macListed(_ item: LibraryItem) -> Bool {
        StoreMacBuild.listed(item.macListed, entry: gameDB.entry(for: item))
    }

    /// An installed game's folder and saves as they are on disk now.
    struct InstalledSizes: Equatable {
        /// The Windows build's folder (or a program's); nil for Steam, whose own record the page shows.
        var game: Int64?
        /// The Mac build's size: a GOG Mac build's app, legendary's record of an Epic one, Steam
        /// for Mac's record.
        var macGame: Int64?
        /// The saves Highball knows the place of: GOG's and Epic's cloud-save folders, Steam
        /// Cloud's own copy for Steam. nil when there is no such place or nothing in it yet.
        var saves: Int64?
    }

    func installedSizes(for item: LibraryItem) async -> InstalledSizes {
        let bottle = bottles.first { $0.name == item.bottleName }
        switch item.source {
        case .steam:
            // The Windows build's size is Steam's own record (LibraryItem.sizeOnDisk); Steam for
            // Mac's install has its own record too.
            let mac = macSteamGames.first { $0.appid == item.steamAppID }.map(\.sizeOnDisk).flatMap { $0 > 0 ? $0 : nil }
            guard let appID = item.steamAppID, let root = bottle.flatMap(SteamLibrary.steamRoot(of:)) else { return InstalledSizes(macGame: mac) }
            return await Task.detached {
                InstalledSizes(macGame: mac, saves: DiskUsage.bytes(at: SteamLibrary.cloudSaveFolders(steamRoot: root, appID: appID)))
            }.value
        case .gog:
            let windows = bottle.flatMap { gogInstalled(item, in: $0) }
            let mac = item.gogID.flatMap { gogMacInstalled[$0] }
            let saves = GOGSaves(store: gogStore)
            return await Task.detached {
                var sizes = InstalledSizes(game: windows.flatMap { DiskUsage.bytes(at: $0.folder) }, macGame: mac.flatMap { DiskUsage.bytes(at: $0.folder) })
                if let windows, let bottle, let client = saves.clientID(for: windows),
                   let locations = (try? saves.locations(clientID: client)) ?? nil {
                    sizes.saves = DiskUsage.bytes(at: locations.compactMap { GOGSaves.resolve($0.template, game: windows, driveC: bottle.driveC) })
                }
                return sizes
            }.value
        case .epic:
            guard let app = item.epicAppName else { return InstalledSizes() }
            let known = epicInstallRecords[app], store = epicStore
            return await Task.detached {
                guard let record = known ?? (try? store.installedGames())?.first(where: { $0.app_name == app }) else { return InstalledSizes() }
                let size = store.fullInstalledSize(app)
                    ?? record.install_path.flatMap { DiskUsage.bytes(at: URL(fileURLWithPath: $0)) } ?? record.install_size
                return InstalledSizes(game: record.isMac ? nil : size, macGame: record.isMac ? size : nil,
                                      saves: record.save_path.flatMap { DiskUsage.bytes(at: URL(fileURLWithPath: $0)) })
            }.value
        default:
            // A program added by hand, a Battle.net game: the folder it lives in.
            let folder = programFolder(for: item)
            return await Task.detached { InstalledSizes(game: folder.flatMap { DiskUsage.bytes(at: $0) }) }.value
        }
    }

    /// The game's cloud-save locations. Returns an empty array for a game without cloud saves
    /// (no client id, or no configuration at GOG), and nil when GOG couldn't be reached. Both
    /// lookups can need GOG: an offline install's client id comes from its build manifest.
    private func gogCloudLocations(_ game: GOGStore.InstalledGame) async -> [GOGSaves.Location]? {
        let saves = GOGSaves(store: gogStore)
        return await Task.detached { () -> [GOGSaves.Location]? in
            do {
                guard let client = try saves.lookUpClientID(for: game) else { return [] }
                return try saves.locations(clientID: client) ?? []
            } catch { return nil }
        }.value
    }

    /// The game's cloud-save folders in this environment: empty for a game without cloud saves,
    /// nil when GOG couldn't be reached.
    private func gogSaveLocations(_ game: GOGStore.InstalledGame, in bottle: Bottle) async -> [(GOGSaves.Location, URL)]? {
        guard let locations = await gogCloudLocations(game) else { return nil }
        return locations.compactMap { location in
            guard let folder = GOGSaves.resolve(location.template, game: game, driveC: bottle.driveC) else {
                appendLog("\(game.title): cloud saves at \(location.template) have no folder here, skipping that one")
                return nil
            }
            return (location, folder)
        }
    }

    /// Answers the open save question once: the alert's buttons and its dismissal both land here,
    /// and only the first answer reaches the waiting sync.
    func resolveGOGSaveConflict(_ choice: GOGSaveConflict.Choice) {
        guard let conflict = gogSaveConflict else { return }
        gogSaveConflict = nil
        conflict.resolve(choice)
    }

    /// One sync, asking the player on a conflict. Before Play the launch waits for the answer;
    /// after the game it is asked whenever the player is back. Returns true when the local and
    /// cloud saves end up in sync.
    @discardableResult
    private func gogSync(_ game: GOGStore.InstalledGame, title: String, location: GOGSaves.Location, folder: URL,
                         direction: GOGSaves.Direction, beforePlay: Bool) async throws -> Bool {
        let saves = GOGSaves(store: gogStore)
        let outcome = await Task.detached { saves.sync(game, location: location, folder: folder, direction: direction) { line in
            Task { @MainActor in self.appendLog(line) }
        } }.value
        switch outcome {
        case .synced:
            savesSynced += 1
            return true
        case .refused:
            // Before Play: this Mac's saves are newer, and the upload after the game takes them.
            // After the game: GOG's cloud is newer and this Mac's saves didn't change, so there was
            // nothing to upload; the download before the next Play brings the cloud's down.
            if beforePlay {
                appendLog("\(title): this Mac has newer saves than GOG's cloud, so nothing was downloaded; they go up after the game")
            } else {
                appendLog("\(title): GOG's cloud has newer saves, so nothing was uploaded; they come down before the next Play")
            }
            return false
        case let .failed(why):
            appendLog("\(title): cloud saves did not sync (\(why)); \(beforePlay ? "playing with the saves on this Mac" : "they stay on this Mac until the next sync")")
            return false
        case .conflict:
            let choice: GOGSaveConflict.Choice = await withCheckedContinuation { continuation in
                // One question at a time: an earlier one still open (another game's) is answered
                // "decide later", which leaves both copies alone, so its launch never waits forever.
                if let pending = gogSaveConflict {
                    appendLog("\(pending.title): cloud saves left as they are this time (\(title) needed the question)")
                    resolveGOGSaveConflict(.skip)
                }
                gogSaveConflict = GOGSaveConflict(title: title, beforePlay: beforePlay) { continuation.resume(returning: $0) }
            }
            let forced: GOGSaves.Direction
            switch choice {
            case .useCloud: forced = .forceDownload
            case .keepMac: forced = .forceUpload
            case .skip:
                appendLog("\(title): cloud saves left as they are this time")
                return false
            }
            // The backup made before the side the player picked replaces the other is kept for good.
            let again = await Task.detached { saves.sync(game, location: location, folder: folder, direction: forced, keepBackups: true) }.value
            switch again {
            case .synced:
                savesSynced += 1
                appendLog("\(title): cloud saves \(choice == .useCloud ? "replaced with GOG's copy" : "uploaded from this Mac"), a copy of what was replaced kept first")
            case let .failed(why): appendLog("\(title): cloud saves did not sync (\(why))")
            case .conflict, .refused: appendLog("\(title): cloud saves did not sync")
            }
            return again == .synced
        }
    }

    func gogSetComet(_ on: Bool, for id: String) {
        if on { gogSettings.cometOff[id] = nil } else { gogSettings.cometOff[id] = GOGSettings.turnedOff }
        gogSettings.save(gogStore)
    }

    func gogSetCloudSaves(_ on: Bool, for id: String) {
        if on { gogSettings.cloudSavesOff.remove(id) } else { gogSettings.cloudSavesOff.insert(id) }
        gogSettings.save(gogStore)
    }

    func gogSetLaunchChoice(_ index: Int?, for id: String) {
        gogSettings.launchChoice[id] = index
        gogSettings.save(gogStore)
        forgetProgramExecutables()
        rebuildLibrary()   // a program added by hand shows its own tile only while the GOG tile plays another
    }

    /// A GOG game the player is asked about before it is removed, because some of its saves
    /// can't be backed up first. Nothing is removed until the player agrees.
    struct GOGRemovalWithoutBackup {
        let id: String
        let title: String
        let bottle: Bottle
        /// What can still be backed up, and the locations that can't; nil when GOG couldn't be
        /// reached to say where the saves are.
        let plan: GOGSaves.UninstallPlan?
        /// Nothing dates the install (GOGStore.history), so the files the game wrote in its folder
        /// can't be told from the installer's and none are copied.
        var gameFolderUncopied = false
    }
    var gogRemovalWithoutBackup: GOGRemovalWithoutBackup?

    /// Saves an uninstall kept, offered to a new install of the game (GOGSaves.KeptSaves).
    struct GOGSavesToPutBack {
        let game: GOGStore.InstalledGame
        let title: String
        let kept: GOGSaves.KeptSaves
    }
    var gogSavesToPutBack: GOGSavesToPutBack?

    /// Installs whose put-back question was answered Not now: asked again the next time Highball
    /// starts, not in this run.
    private var gogPutBackLater: Set<String> = []

    /// Offers, once per install, to put back saves an uninstall kept of the same game. Only once
    /// Highball has set the install up (its setup could replace what is put back) and while the
    /// game isn't running.
    private func offerKeptGOGSaves() {
        guard gogSavesToPutBack == nil else { return }
        let saves = GOGSaves(store: gogStore)
        let all = saves.keptSaves()   // one read, not one per installed game
        guard !all.isEmpty else { return }
        for bottle in bottles {
            for game in gogInstalledByBottle[bottle.name] ?? [] {
                guard let kept = GOGSaves.toOffer(all[game.id], to: game),
                      !gogPutBackLater.contains(game.folder.standardizedFileURL.path),
                      !gogStore.hasManifest(game) || GOGStore.setupDone(for: game, driveC: bottle.driveC),
                      !runningSessions.contains(where: { $0.libraryID == "gog:\(game.id)" && $0.bottleName == bottle.name }) else { continue }
                gogSavesToPutBack = GOGSavesToPutBack(game: game, title: game.title, kept: kept)
                return
            }
        }
    }

    enum PutBackAnswer { case putBack, notNow, dontAskAgain }

    /// The answer to the put-back question. Not now asks again the next time Highball starts;
    /// the other two answer that install for good.
    func gogPutBackSaves(_ answer: PutBackAnswer) {
        guard let pending = gogSavesToPutBack else { return }
        gogSavesToPutBack = nil
        let saves = GOGSaves(store: gogStore)
        if answer == .notNow {
            gogPutBackLater.insert(pending.game.folder.standardizedFileURL.path)
        } else {
            saves.markAsked(pending.game)
        }
        guard answer == .putBack else { offerKeptGOGSaves(); return }
        Task {
            do {
                let count = try await Task.detached { try saves.putBack(pending.kept, into: pending.game) }.value
                appendLog("\(pending.title): \(count) saved file\(count == 1 ? "" : "s") put back from \(pending.kept.date.formatted()), what was there copied to save-backups first")
            } catch {
                fail(HighballError.failed(String(format: L("Highball could not put back all of %@'s saves: %@"), pending.title, error.localizedDescription)))
            }
            offerKeptGOGSaves()
        }
    }

    /// The player agreed to remove the game although some of its saves can't be backed up.
    func gogRemoveWithoutBackup() {
        guard let pending = gogRemovalWithoutBackup else { return }
        gogRemovalWithoutBackup = nil
        appendLog("\(pending.title): removing it without a backup of every save, as asked")
        gogUninstall(id: pending.id, title: pending.title, in: pending.bottle, agreed: pending)
    }

    /// Removes a GOG game from an environment: backs up its saves inside the game's folder (the
    /// cloud-save folders, and what the game wrote there since Highball set it up), runs the
    /// game's own uninstaller when an offline installer left one (it cleans the registry), then
    /// deletes the folder and what gogdl kept about the game. When some saves can't be backed up
    /// (GOG unreachable, a location Highball can't resolve, or nothing dates the install so the
    /// game's own files in its folder can't be told apart), the player is asked first
    /// (gogRemovalWithoutBackup); `agreed` is their go-ahead. `deleteSaves` copies nothing and
    /// also deletes the game's save folders elsewhere in the environment.
    private func gogUninstall(id: String, title: String, in bottle: Bottle, deleteSaves: Bool = false,
                              agreed: GOGRemovalWithoutBackup? = nil) {
        guard let game = gogInstalledByBottle[bottle.name]?.first(where: { $0.id == id }) else { return }
        let store = gogStore
        let others = gogInstalledByBottle.filter { $0.key != bottle.name }.values.joined().filter { $0.id == id }.map(\.folder)
        runBusy(String(format: L("Removing %@"), title),
                done: DoneState(title: String(format: L("%@ removed"), title), ctaTitle: nil, cta: nil),
                stop: .killBottle(bottle, label: L("Stop"))) { [self] in
            // The game folder copy tells the game's files from the installer's by when the install
            // was set up or installed; with neither, Keep can't copy them and must say so.
            let datable = GOGSaves.canTellGameFiles(game, driveC: bottle.driveC)
            let plan: GOGSaves.UninstallPlan
            if let agreed {
                plan = agreed.plan ?? GOGSaves.UninstallPlan()
            } else {
                stage = L("Finding the game's saves")
                let found = await gogCloudLocations(game).map { GOGSaves.uninstallPlan($0, game: game, driveC: bottle.driveC) }
                if deleteSaves {
                    plan = found ?? GOGSaves.UninstallPlan()
                    if found == nil { appendLog("\(title): GOG couldn't be reached, so save folders outside the game's folder stay") }
                } else if let found, found.cannotBackUp.isEmpty, datable {
                    plan = found
                } else {
                    gogRemovalWithoutBackup = GOGRemovalWithoutBackup(id: id, title: title, bottle: bottle, plan: found,
                                                                      gameFolderUncopied: !datable)
                    busyDoneOverride = .handedOff   // the question takes over; nothing was removed
                    return
                }
                try checkStopped()
            }
            // Saves inside the game's folder would be deleted with it, so back them up before
            // anything runs, and stop if a backup fails. These backups are never pruned.
            let saves = GOGSaves(store: store)
            var kept: [(name: String, folder: URL, backup: URL)] = []
            if !deleteSaves {
                stage = L("Keeping a copy of the game's saves")
                for (location, folder) in plan.backUp {
                    if let copy = try await Task.detached(operation: { try saves.backUpLocal(game, location: location, folder: folder, kept: true) }).value {
                        appendLog("\(title): saves inside the game's folder copied to \(copy.path)")
                        kept.append((location.name, folder, copy))
                    }
                    try checkStopped()   // a detached copy runs on through a Stop: nothing is removed after one
                }
                let skipping = plan.backUp.map(\.folder)
                if let copy = try await Task.detached(operation: { try saves.backUpGameFolder(game, driveC: bottle.driveC, skipping: skipping) }).value {
                    let (files, bytes) = GOGSaves.contents(of: copy)
                    appendLog("\(title): \(files) file\(files == 1 ? "" : "s") the game wrote in its folder (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))) copied to \(copy.path)")
                    kept.append((GOGSaves.gameFolder.name, game.folder, copy))
                }
            }
            try checkStopped()
            let uninstaller = game.folder.appending(path: "unins000.exe")
            if FileManager.default.fileExists(atPath: uninstaller.path), let engine = engine(for: bottle) {
                stage = L("Running the game's own uninstaller")
                appendLog("\(title): running its own uninstaller")
                let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
                _ = try? await runner.run([uninstaller.path, "/VERYSILENT", "/ProductId=\(id)", "/galaxyclient", "/KEEPSAVES"],
                                          renderer: .wined3d, label: "gog-uninstall-\(id)")
            }
            if FileManager.default.fileExists(atPath: game.folder.path) {
                // One call with no progress of its own, and a big game is tens of thousands of files.
                stage = L("Deleting the game's files")
                // An install Highball listed loses only its own files, as on Steam: a mod, a patch or a
                // Mac build the player put beside it stays (#652). Asked to delete the saves too, or
                // with no list (installed before Highball kept one), the whole folder goes as before.
                let left = deleteSaves ? nil : await Task.detached { GOGStore.removeInstallFiles(of: game) }.value
                if let left {
                    if !left.isEmpty {
                        appendLog("\(title): \(left.count) file\(left.count == 1 ? "" : "s") the install didn't put there stay in \(game.folder.path)")
                    }
                } else {
                    try await Task.detached { try FileManager.default.removeItem(at: game.folder) }.value
                }
            }
            let elsewhere = GOGStore.otherInstallsRemain(id, removingFrom: bottle.name, installedByBottle: gogInstalledByBottle,
                                                         macInstalls: Set(gogMacInstalled.keys))
            store.forget(id, otherInstallsRemain: elsewhere)
            GOGSaves(store: store).forget(game)
            try? FileManager.default.removeItem(at: GOGStore.setupMarker(for: game, driveC: bottle.driveC))
            try? FileManager.default.removeItem(at: GOGStore.historyFile(for: game, driveC: bottle.driveC))
            if deleteSaves {
                let (removed, leftAlone) = saves.removeSaves(plan, game: game, driveC: bottle.driveC)
                for folder in removed { appendLog("\(title): saves at \(folder.path) deleted, as asked") }
                for folder in leftAlone { appendLog("\(title): saves at \(folder.path) left in place: they are outside this environment, or hold other things Highball keeps") }
            }
            // Recorded once the folder is gone, so this install is never offered its own saves.
            saves.keep(kept, of: game, otherInstalls: others)
            appendLog("\(title): removed from \(bottle.name)")
            refreshInstalledGames()   // the tile leaves now, not at the next folder watch
        }
    }

    func setDpi(_ scale: Int, retinaAt100: Bool? = nil, in bottle: Bottle) {
        guard let engine = engine(for: bottle) else { return }
        var copy = bottle
        copy.settings.dpiScale = scale
        if let retinaAt100 { copy.settings.retinaAt100 = retinaAt100 }
        update(copy)
        let retina = copy.settings.retinaAt100
        runBusy(L("Applying display scaling"), showLogSheet: false) { [self] in
            try await WineRunner(paths: paths, engine: engine, bottle: copy).setDpi(logPixels: scale, retinaAt100: retina)
        }
    }

    func killBottle(_ bottle: Bottle) {
        guard let engine = engine(for: bottle) else { return }
        try? WineRunner(paths: paths, engine: engine, bottle: bottle).kill()
    }

    /// True while any Wine process from any bottle is alive. Every Wine process (wineserver,
    /// preloaders, services) runs from the engines directory, so its path in `ps` is the marker.
    func wineProcessesRunning() -> Bool {
        SessionWatch.currentProcessList().contains(paths.engines.path)
    }

    /// Stop every bottle's wineserver (and with it all Windows processes).
    func killAllBottles() {
        for bottle in bottles { killBottle(bottle) }
    }

    /// Quitting with Stop Everything: comet is a Mac process, outside the environments.
    func stopGOGComets() { GOGComet(store: gogStore).stopStrays() }

    func loadGPTKLicense() {
        for candidate in [Self.repoRoot?.appending(path: "spike/d3dmetal-license.txt"),
                          Bundle.main.url(forResource: "d3dmetal-license", withExtension: "txt")].compactMap({ $0 }) {
            if let text = try? String(contentsOf: candidate, encoding: .utf8) { gptkLicenseText = text; return }
        }
        gptkLicenseText = L("License text unavailable locally. Read it at github.com/Gcenx/game-porting-toolkit (License.pdf) before accepting.")
    }

    // MARK: Resource lookup (repo checkout or app bundle)

    nonisolated static var repoRoot: URL? {
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        for _ in 0..<6 {
            if FileManager.default.fileExists(atPath: dir.appending(path: "spike/engine-manifest.json").path) { return dir }
            dir.deleteLastPathComponent()
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        if FileManager.default.fileExists(atPath: cwd.appending(path: "spike/engine-manifest.json").path) { return cwd }
        return nil
    }

    static var bundledManifest: URL? {
        Bundle.main.url(forResource: "engine-manifest", withExtension: "json")
            ?? repoRoot?.appending(path: "spike/engine-manifest.json")
    }

    /// Every engine manifest this install may see: the bundled ones minus those whose channel it
    /// does not get (EngineChannels; a preview line ships hidden). A bottle can move to any of
    /// them; one that is not installed downloads first.
    static var knownManifests: [EngineManifest] {
        let defaults = UserDefaults.standard
        let beta = defaults.bool(forKey: UpdateChannels.betaDefaultsKey)
        let preview = defaults.bool(forKey: EngineChannels.previewDefaultsKey)
        let optedIn = previewOptIns
        return bundledManifests.filter { EngineChannels.visible($0, beta: beta, preview: preview, optedIn: optedIn) }
    }

    /// Preview engines the player took from Play for a game (EngineChannels.optInDefaultsKey).
    static var previewOptIns: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: EngineChannels.optInDefaultsKey) ?? [])
    }

    static func optInPreview(_ id: String) {
        var ids = UserDefaults.standard.stringArray(forKey: EngineChannels.optInDefaultsKey) ?? []
        guard !ids.contains(id) else { return }
        ids.append(id)
        UserDefaults.standard.set(ids, forKey: EngineChannels.optInDefaultsKey)
    }

    /// Every engine manifest the app ships, visible or not: the default one plus
    /// `engines/*.json` (previous engines kept for rollback, candidates offered in Advanced,
    /// lines still in preview).
    static var bundledManifests: [EngineManifest] {
        var urls: [URL] = []
        if let m = bundledManifest { urls.append(m) }
        if let dir = Bundle.main.resourceURL?.appending(path: "engines"),
           let more = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            urls += more.filter { $0.pathExtension == "json" }
        } else if let dir = repoRoot?.appending(path: "spike/engines"),
                  let more = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            urls += more.filter { $0.pathExtension == "json" }
        }
        var seen = Set<String>()
        return urls.compactMap { try? EngineManifest.load(from: $0) }.filter { seen.insert($0.id).inserted }
    }

    /// Installed-marker results per bottle, keyed by system.reg's modification time so the
    /// registry text (12 MB on a busy bottle) is read once per change, not on every render.
    private var installedTweaksCache: [String: (regModified: Date, ids: Set<String>)] = [:]
    func tweakIsInstalled(_ recipe: HighballKit.Recipe, in bottle: Bottle) -> Bool {
        let reg = bottle.url.appending(path: "system.reg")
        let modified = (try? FileManager.default.attributesOfItem(atPath: reg.path)[.modificationDate] as? Date) ?? .distantPast
        if let hit = installedTweaksCache[bottle.name], hit.regModified == modified { return hit.ids.contains(recipe.id) }
        let ids = Set(Self.tweakRecipes().filter { $0.isInstalled(in: bottle) }.map(\.id))
        installedTweaksCache[bottle.name] = (modified, ids)
        return ids.contains(recipe.id)
    }

    /// Takes a registry-only tweak back off an environment: each value it set is deleted, so Wine
    /// uses its own default again, and the environment stops if nothing runs in it, since drivers
    /// such as the controller bus read their options when the environment starts. A DualSense player
    /// with "Controllers through SDL" installed had no way back short of regedit (Discord, 2026-10-19).
    func removeTweak(_ recipe: HighballKit.Recipe, from bottle: Bottle) {
        guard recipe.isRemovable, let engine = engine(for: bottle) else { return }
        runBusy(String(format: L("Removing %@"), recipe.title)) { [self] in
            let runner = WineRunner(paths: paths, engine: engine, bottle: bottle)
            for value in recipe.registryValues { try await runner.regDelete(key: value.key, name: value.name) }
            let stopped = ProcessTable.liveServer(forPrefix: bottle.url) != nil && ProcessTable.isIdle(prefix: bottle.url)
            if stopped { _ = try? runner.kill() }
            await MainActor.run {
                var copy = self.bottles.first { $0.name == bottle.name } ?? bottle
                copy.settings.recipes.removeAll { $0 == recipe.id }
                self.update(copy)
                self.appendLog("\(recipe.title) removed from \(bottle.name): its registry values are gone, so Wine uses its defaults again"
                               + (stopped ? "; the idle environment stopped so its next start reads them." : ". Stop the environment once so programs see it."))
            }
        }
    }

    /// A runtime a game's own first-run setup installed (Steam runs the Visual C++ redist for
    /// most games) registers itself like Highball's install does, but leaves Wine's built-in
    /// copies of its DLLs in front of the real ones, and a launcher that checks those files
    /// says the runtime is missing (Meccha Chameleon's, highball-db#105). Highball's own
    /// install sets overrides for that; this sets the same ones, once, for a runtime the
    /// checklist sees installed without Highball having installed it. Registry only: nothing
    /// is downloaded, and the game's processes read the registry at their start, so a running
    /// Steam client does not need restarting.
    func adoptRuntimesInstalledByGames(in bottle: Bottle, engine: InstalledEngine) async {
        for tweak in Self.tweakRecipes() where !bottle.settings.recipes.contains(tweak.id) && tweakIsInstalled(tweak, in: bottle) {
            var registryOnly = tweak
            registryOnly.steps = tweak.steps.filter { step in
                switch step {
                case .registry, .dllOverride: return true
                default: return false
                }
            }
            registryOnly.requires = nil
            registryOnly.renderer = nil
            guard !registryOnly.steps.isEmpty else { continue }
            var runner = RecipeRunner(paths: paths, engine: engine, bottle: bottle)
            do {
                _ = try await runner.apply(registryOnly)
                appendLog("\(tweak.title) was installed by a game's own setup; set the overrides Highball's install sets, so programs find the real files.")
            } catch {
                appendLog("\(tweak.title) is installed but its overrides could not be set: \(error.localizedDescription)")
            }
        }
    }

    /// Starts the switch the engine page confirmed. The work is the same move as before, on the
    /// activity strip like every long operation; the page only watches it.
    func startEngineTransition(_ t: EngineTransition) {
        guard !busy, let bottle = bottles.first(where: { $0.name == t.bottleName }) else { return }
        engineSwitchStep = nil
        engineSwitchSucceeded = nil
        moveBottle(bottle, toEngineID: t.targetID, done: DoneState(title: L("Engine switched"), ctaTitle: nil, cta: nil))
        // moveBottle returns at once; the outcome is read when the operation ends.
        Task { @MainActor [weak self] in
            while let self, self.busy { try? await Task.sleep(for: .milliseconds(300)) }
            guard let self else { return }
            let moved = self.bottles.first { $0.name == t.bottleName }?.settings.engineID == t.targetID
            self.engineSwitchSucceeded = moved
            if moved { self.engineSwitchStep = .done }
        }
    }

    /// The programs an environment has, by name, for the switch page: installed Steam games,
    /// then the programs added by hand.
    func programNames(in bottle: Bottle) -> [String] {
        let games = (gamesByBottle[bottle.name] ?? []).filter(\.isInstalled).map(\.name)
        return games + bottle.settings.pins.map(\.name)
    }

    /// What the bottle's Engine picker lists: installed engines, then known ones to download.
    /// Whether `bottle` may move to `target` (EngineStore.sameArch). The bottle's engine is read
    /// from the installed list, and from the bundled manifests only when its folder is gone.
    func canMove(_ bottle: Bottle, to target: EngineManifest) -> Bool {
        let id = bottle.settings.engineID
        let arch = engines.first { $0.id == id }?.manifest.arch ?? Self.bundledManifests.first { $0.id == id }?.arch
        return EngineStore.sameArch(current: arch, target: target.arch)
    }

    /// The compact picker on game pages keeps its compatible-engine menu.
    func offeredEngines(for bottle: Bottle) -> [EngineStore.OfferedEngine] {
        EngineStore.offeredEngines(installed: engines, known: Self.knownManifests, current: bottle.settings.engineID,
                                   allRevisions: UserDefaults.standard.bool(forKey: EngineStore.showOlderRevisionsKey))
    }

    /// Moves a bottle to an engine by id, installing it first when it is only known from a
    /// bundled manifest. Licenses accepted on any installed engine carry over.
    func moveBottle(_ bottle: Bottle, toEngineID id: String, done: DoneState? = nil) {
        guard !busy else { return }
        if let target = engines.first(where: { $0.id == id })?.manifest ?? Self.knownManifests.first(where: { $0.id == id }),
           !canMove(bottle, to: target) {
            appendLog("\(bottle.name) stays on \(bottle.settings.engineID): \(id) is built for another architecture, and an environment does not move between the two")
            return
        }
        if let target = engines.first(where: { $0.id == id })?.manifest ?? Self.knownManifests.first(where: { $0.id == id }),
           !target.runs(onMacOS: EngineManifest.currentMacOS) {
            fail(HighballError.failed(String(format: L("This engine requires macOS %@ or later."), target.minMacOS))); return
        }
        if let installed = engines.first(where: { $0.id == id }) { moveBottle(bottle, to: installed, done: done); return }
        guard let manifest = Self.knownManifests.first(where: { $0.id == id }) else { return }
        let accepted = Set(engines.flatMap { $0.manifest.acceptedLicenses ?? [] })
        let title = String(format: L("Downloading engine %@"), manifest.id)
        runBusy(title, expected: L("usually a few minutes"),
                done: done ?? DoneState(title: L("Engine switched"), ctaTitle: nil, cta: nil),
                stop: .cancelTask(label: L("Stop"))) { [self] in
            let fresh = try await engineStore.install(manifest, accepted: accepted) { name, received, total in
                Task { @MainActor in self.reportDownload(name, received: received, total: total) }
            }
            await MainActor.run { self.appendLog("engine \(fresh.id) installed"); self.refresh() }
            try await performMove(bottle, to: fresh)
        }
    }

    /// All bundled dependency ("tweak") recipes, for the Dependencies section in bottle settings.
    static func tweakRecipes() -> [HighballKit.Recipe] {
        var dirs: [URL] = []
        if let res = Bundle.main.resourceURL { dirs.append(res) }
        if let root = repoRoot { dirs.append(root.deletingLastPathComponent().appending(path: "highball-db/recipes/tweaks")) }
        var out: [String: HighballKit.Recipe] = [:]
        for dir in dirs {
            for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where url.pathExtension == "json" {
                if let r = try? HighballKit.Recipe.load(from: url), r.kind == .tweak, out[r.id] == nil { out[r.id] = r }
            }
        }
        return out.values.sorted { $0.title < $1.title }
    }

    /// Reads a recipe from the bundle or a sibling checkout. Nonisolated because recipe
    /// application resolves dependencies off the main actor: it touches no app state.
    nonisolated static func recipe(_ id: String) -> HighballKit.Recipe? {
        if let url = Bundle.main.url(forResource: id, withExtension: "json"),
           let r = try? HighballKit.Recipe.load(from: url) { return r }
        guard let root = repoRoot else { return nil }
        for base in [root.appending(path: "recipes"), root.deletingLastPathComponent().appending(path: "highball-db/recipes")] {
            for sub in ["launchers", "games", "tweaks"] {
                let url = base.appending(path: "\(sub)/\(id).json")
                if let r = try? HighballKit.Recipe.load(from: url) { return r }
            }
        }
        return nil
    }

    static let launcherRecipes = ["steam", "epic-games", "battle-net", "gog-galaxy", "ea-app", "ubisoft-connect", "rockstar"]
}

import UniformTypeIdentifiers

extension UTType {
    static let exe = UTType(filenameExtension: "exe")
    static let msi = UTType(filenameExtension: "msi")
    static let bat = UTType(filenameExtension: "bat")
}
