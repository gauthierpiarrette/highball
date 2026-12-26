import AppKit
import HighballCLI
import HighballKit
import Sparkle
import SwiftUI

@main
enum HighballEntryPoint {
    @MainActor static func main() {
        if HighballCommand.filterServerLogIfRequested() { return }
        // The bundle executable is Highball. The CLI symlink is lowercase, including on APFS
        // volumes that treat these names as equal. Check argv[0] before resolving the symlink.
        if CommandLine.arguments.first?.split(separator: "/").last == "highball" {
            Task {
                await HighballCommand.main()
                exit(EXIT_SUCCESS)
            }
            dispatchMain()
        }
        HighballApp.main()
    }
}

struct HighballApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var state = AppState()

    var body: some Scene {
        // The main window group is declared first: it is the scene SwiftUI opens at launch.
        // Settings comes after it and is non-restorable (SettingsView), so a session that ended
        // with only Settings open cannot come back as Settings alone (issue #58).
        WindowGroup("Highball", id: "main") {
            ContentView()
                // One library window handles every play link; without this SwiftUI opens a new
                // window per link, one per Mac-app stub started (issue #53).
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .environment(state)
                .tint(HB.amber)
                .preferredColorScheme(.dark)
                .frame(minWidth: 820, minHeight: 560)
                .onAppear { state.refresh(); state.sweepTrash(); delegate.appState = state }
                .onOpenURL { url in state.open(url: url) }
                .alert(L("Rosetta is not working on this Mac"),
                       isPresented: Binding(get: { state.rosettaMissing }, set: { if !$0 { state.rosettaMissing = false } })) {
                    Button(L("Install Rosetta")) { state.installRosettaNow() }
                    Button(L("Not now"), role: .cancel) { state.rosettaMissing = false }
                } message: { Text(L("Highball's Wine engine is Intel code and needs Rosetta, Apple's translation layer. A macOS update can remove it. Highball can install it now, or run in Terminal: softwareupdate --install-rosetta --agree-to-license")) }
                .alert(String(format: L("Open %@ in Highball?"), state.pendingPlayLink?.title ?? ""),
                       isPresented: Binding(get: { state.pendingPlayLink != nil }, set: { if !$0 { state.pendingPlayLink = nil } })) {
                    Button(L("Play")) { if let item = state.pendingPlayLink { state.pendingPlayLink = nil; state.play(item) } }
                    Button(L("Cancel"), role: .cancel) { state.pendingPlayLink = nil }
                } message: { Text(L("This link did not come from one of your Highball apps, so it asks first.")) }
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .newItem) {
                if let bottle = state.defaultSteamBottle {
                    Button(state.steamLauncherTitle(in: bottle)) { state.showSteam(in: bottle) }
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                        .disabled(state.busy)
                }
                if !state.otherSteamBottles.isEmpty {
                    Menu(L("Steam in another environment")) {
                        ForEach(state.otherSteamBottles, id: \.name) { b in
                            Button(b.name) { state.showSteam(in: b) }
                        }
                    }
                    .disabled(state.busy)
                }
                Button(L("A Windows program I have…")) { state.chooseProgramToRun() }
                    .keyboardShortcut("o")
                    .disabled(state.busy || state.bottles.isEmpty)
            }
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView(updater: delegate.updaterController.updater)
                // Cleanup after a crash or a "leave running" quit — no Activity Monitor needed.
                Button(L("Stop All Windows Processes")) { state.killAllBottles() }
                // Pre-filled GitHub issue: version, chip/macOS, newest log tail (issue #7).
                Button(L("Report a Problem…")) {
                    NSWorkspace.shared.open(BugReport.url(version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"))
                }
            }
        }
        Settings { SettingsView().environment(state).preferredColorScheme(.dark) }
    }
}

/// "Check for Updates…" menu item, enabled/disabled by Sparkle's own state.
struct CheckForUpdatesView: View {
    @ObservedObject private var model: CheckForUpdatesViewModel
    private let updater: SPUUpdater

    init(updater: SPUUpdater) {
        self.updater = updater
        self.model = CheckForUpdatesViewModel(updater: updater)
    }

    var body: some View {
        Button(L("Check for Updates…")) { updater.checkForUpdates() }
            .disabled(!model.canCheckForUpdates)
    }
}

final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates = false
    init(updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
    }
}

/// Sparkle asks which channels an install may see. Everyone sees stable; "Get beta builds"
/// in Settings adds the beta channel, where each release soaks a day or two first.
final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UpdateChannels.allowed(beta: UserDefaults.standard.bool(forKey: UpdateChannels.betaDefaultsKey))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Owned here because Sparkle holds its delegate weakly.
    let updaterDelegate: UpdaterDelegate
    /// Sparkle: reads SUFeedURL and SUPublicEDKey from Info.plist; no-ops in bare dev builds without them.
    let updaterController: SPUStandardUpdaterController

    override init() {
        let delegate = UpdaterDelegate()
        updaterDelegate = delegate
        #if DEBUG
        // A dev build is 0.0.0-dev, so any check would offer to replace it with the latest release.
        let startUpdater = false
        #else
        let startUpdater = true
        #endif
        updaterController = SPUStandardUpdaterController(startingUpdater: startUpdater, updaterDelegate: delegate, userDriverDelegate: nil)
        super.init()
    }
    /// Set from the App's onAppear so quit-time can reach the bottles.
    weak var appState: AppState? { didSet { flushPendingOpens() } }
    /// Files Finder asked us to open before the window existed (a double-click that launched the app).
    private var pendingOpens: [URL] = []

    /// Finder's double-click and Open With land here (issue #90); the app declares .exe, .msi and
    /// .bat in its Info.plist. A cold launch delivers them before the state is wired, so they wait.
    func application(_ application: NSApplication, open urls: [URL]) {
        pendingOpens += urls
        flushPendingOpens()
    }

    private func flushPendingOpens() {
        guard let state = appState, !pendingOpens.isEmpty else { return }
        let urls = pendingOpens; pendingOpens = []
        Task { @MainActor in for url in urls { state.open(url: url) } }
    }

    /// Wine processes survive the app (they're not children of its lifetime), so quitting while a
    /// game or Steam runs would strand them with no UI attached. Ask instead of leaking.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let state = appState, state.wineProcessesRunning() else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = L("Windows programs are still running")
        alert.informativeText = L("Stop them and quit, or leave them running? A game left running keeps playing without Highball — quit it from inside the game when you're done.")
        alert.addButton(withTitle: L("Stop Everything & Quit"))
        alert.addButton(withTitle: L("Leave Running & Quit"))
        alert.addButton(withTitle: L("Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            state.killAllBottles()
            state.stopGOGComets()
            return .terminateNow
        case .alertSecondButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        appState?.refreshShortcutIndex()
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState?.stopEpicInstall()
        appState?.stopGOGInstall()
        DiscordPresence.shared.setEnabled(false)
        DiscordPresence.shared.stop()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The UI is dark by design (preferredColorScheme), but AppKit chrome (scroll bars,
        // alerts, menus, open panels) follows the window appearance, which stayed light on a
        // light-mode Mac: a pale scroll bar down a dark library. One appearance for everything.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        // Works as a bare SwiftPM executable during development: give it a real UI presence.
        // A bundled app is activated by macOS on its own; forcing it here would also drag
        // Highball in front of a game a Mac-app stub just started with `open -g` (issue #53).
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            // A bare executable has no bundle icon, so give its Dock tile the png. A bundled app
            // keeps the one macOS draws from Assets.car, which is the Liquid Glass icon on macOS 26
            // and later; setting the png there would replace it with a flat copy.
            if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
               let icon = NSImage(contentsOf: iconURL) {
                NSApp.applicationIconImage = icon
            }
        }
        // Issue #58: if window restoration brought back only the Settings window, open the main
        // one. SettingsView asks for it as it appears; this is the fallback once launch settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainWindow.ensureOpen() }
    }
    /// Closing the library while a game or Steam runs keeps Highball open in the Dock. Quitting
    /// there put the "still running" question on top of the game, with Stop as its default
    /// button, and a HoYoPlay user (discussion #132) read it as the game telling them to quit.
    /// A Dock click brings the window back (applicationShouldHandleReopen). With nothing from
    /// Windows running, closing the last window quits as before.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(appState?.wineProcessesRunning() ?? false)
    }

    /// Dock click with only Settings on screen: SwiftUI sees a visible window and opens nothing,
    /// so bring the main window back ourselves (issue #58).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !MainWindow.isOpen, MainWindow.opener != nil else { return true }
        MainWindow.ensureOpen()
        return false
    }
}

struct ContentView: View {
    @Environment(AppState.self) private var state
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif
    @State private var showAddGames = false

    /// Where a dropped or chosen program runs: the environment page it came from, else the default.
    private var runTarget: Bottle? {
        state.bottles.first { $0.name == state.pendingRunBottle } ?? state.defaultBottle
    }

    var body: some View {
        @Bindable var state = state
        screen
        // Everything that takes time lives on one strip at the bottom, never modal (UX plan 0.5).
        .safeAreaInset(edge: .bottom, spacing: 0) { ActivityStrip() }
        // A Windows program dropped anywhere on the window, or picked from Add games and ⌘O,
        // runs in the environment it was dropped on, else the default one.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                if ["exe", "msi", "bat"].contains(url.pathExtension.lowercased()) {
                    Task { @MainActor in state.pendingRunBottle = nil; state.pendingRun = url }
                } else if AppState.isDiscImage(url) {
                    Task { @MainActor in state.openDiscImage(url, in: nil) }
                } else {
                    Task { @MainActor in
                        state.fail(HighballError.failed(String(format: L("'%@' isn't a Windows program. You can drop .exe, .msi or .bat files here."), url.lastPathComponent)))
                    }
                }
            }
            return true
        }
        .runDroppedDialog(state, target: runTarget)
        .sheet(isPresented: $state.showLog) { LogSheet() }
        .sheet(isPresented: $state.showGPTKLicense) { GPTKLicenseSheet() }
        .d3dMetalAsk(state)
        .engineAsk(state)
        .updateAsk(state)
        .previewAsk(state)
        .previewMoveAsk(state)
        .macOSAsk(state)
        .uninstallAsk(state)
        .macVersionAsks(state)
        .rendererTrialAsk(state)
        .modesetTrialAsk(state)
        .homeMoveAsk(state)
        .sheet(isPresented: $state.showEpicSignIn) { EpicSignInSheet() }
        .sheet(isPresented: $state.showGOGSignIn) { GOGSignInSheet() }
        .epicGameUpdateAsk(state)
        .gogSaveConflictAsk(state)
        .gogRemovalWithoutBackupAsk(state)
        .epicRemovalWithoutCopyAsk(state)
        .gogPutBackSavesAsk(state)
        .epicPutBackSavesAsk(state)
        .sheet(item: $state.engineTransition) { t in EngineTransitionSheet(transition: t) }
        #if DEBUG
        // Screenshot runs only: HB_SHOW_ENGINE_SWITCH="<environment>><engine id>" opens the switch
        // page at launch, since a script cannot click through Settings; a trailing "!" also starts
        // the switch, to capture the steps as they run. Compiled out of releases.
        .task {
            guard var spec = ProcessInfo.processInfo.environment["HB_SHOW_ENGINE_SWITCH"] else { return }
            let start = spec.hasSuffix("!")
            if start { spec.removeLast() }
            guard let cut = spec.firstIndex(of: ">") else { return }
            try? await Task.sleep(for: .seconds(4))
            let t = AppState.EngineTransition(bottleName: String(spec[..<cut]), targetID: String(spec[spec.index(after: cut)...]))
            state.engineTransition = t
            if start {
                try? await Task.sleep(for: .seconds(2))
                state.debugStartEngineTransition = true
            }
        }
        // HB_DEBUG_RUN="<environment>|<path to an .exe>" runs it as a drop on the environment
        // would, so a script can see where its window opens. On an M4 with macOS 27 (2026-10-05)
        // Notepad on both engines and Steam's sign-in on Wine 11 came to the front by themselves
        // when Highball started them; Steam's stayed behind only while a macOS prompt held the front.
        .task {
            guard let spec = ProcessInfo.processInfo.environment["HB_DEBUG_RUN"],
                  let cut = spec.firstIndex(of: "|") else { return }
            try? await Task.sleep(for: .seconds(4))
            guard let bottle = state.bottles.first(where: { $0.name == String(spec[..<cut]) }) else { return }
            state.runDropped(URL(fileURLWithPath: String(spec[spec.index(after: cut)...])), in: bottle, andPin: false)
        }
        // HB_DEBUG_STEAM="<environment>" opens that environment's Steam as its row's Show does,
        // so a script can see which mode the window starts in (highball#268).
        .task {
            guard let name = ProcessInfo.processInfo.environment["HB_DEBUG_STEAM"] else { return }
            try? await Task.sleep(for: .seconds(4))
            guard let bottle = state.bottles.first(where: { $0.name == name }) else { return }
            state.showSteam(in: bottle)
        }
        // HB_DEBUG_SETTINGS="<environment>" opens the Settings window on that environment's settings
        // page (EnvironmentsPane pushes it), so a script can capture the page without a click.
        .task {
            guard ProcessInfo.processInfo.environment["HB_DEBUG_SETTINGS"] != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            state.settingsTab = .environments
            openSettings()
        }
        // HB_DEBUG_PLAY="<library item id>" presses Play on that tile, so a script can capture
        // the questions Play asks (the engine ask, highball-db#318; the preview asks, 0.10.19 and 0.10.20).
        // HB_DEBUG_ACCEPT=1 then answers a preview ask with "Use the preview engine" and notes the next question.
        .task {
            guard let id = ProcessInfo.processInfo.environment["HB_DEBUG_PLAY"] else { return }
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(1))
                guard let item = state.libraryItems.first(where: { $0.id == id }) else { continue }
                state.play(item)
                debugNote(state.paths.logs, "HB_DEBUG_PLAY \(id) in \(item.bottleName ?? "-"): \(debugAsks(state))")
                if ProcessInfo.processInfo.environment["HB_DEBUG_ACCEPT"] == "1", state.pendingPreview != nil {
                    state.acceptPreview()
                    debugNote(state.paths.logs, "HB_DEBUG_PLAY \(id) after Use the preview engine: \(debugAsks(state))")
                }
                return
            }
            debugNote(state.paths.logs, "HB_DEBUG_PLAY \(id): no such tile among \(state.libraryItems.count)")
        }
        #endif
        .errorAlert(state)
        .sheet(isPresented: Binding(get: { state.showErrorDetails }, set: { state.showErrorDetails = $0 })) {
            ErrorDetailsSheet(text: state.errorDetailsText)
        }
        .crashAlert(state, title: crashTitle)
    }

    /// The window itself: the unplugged-drive screen, onboarding, or the library.
    @ViewBuilder private var screen: some View {
        if let missing = state.homeUnavailable {
            VStack(spacing: 14) {
                Image(systemName: "externaldrive.badge.questionmark").font(.system(size: 44)).foregroundStyle(.secondary)
                Text(L("Your Highball folder is not connected")).font(.title2.bold())
                Text(String(format: L("Highball keeps its engines and environments in %@, and that location is not available right now. Connect the drive and relaunch, or go back to the default location on this Mac."), missing.path))
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 520)
                HStack {
                    Button(L("Relaunch")) { AppState.relaunch() }.buttonStyle(.borderedProminent)
                    Button(L("Use the default location")) { state.useDefaultHome() }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(40)
        } else if state.needsOnboarding {
            OnboardingView()
        } else {
            // One library, full width (UX plan Phase 1): no sidebar, no bottles in the way.
            // Environments and the engine live in Settings (⌘,).
            NavigationStack {
                LibraryView()
                    .navigationDestination(isPresented: $showAddGames) { AddGamesView() }
                    .navigationDestination(for: EnvironmentSettingsDestination.self) { destination in
                        if let bottle = state.bottles.first(where: { $0.name == destination.name }) {
                            EnvironmentSettingsPage(bottle: bottle)
                        }
                    }
                    .toolbar {
                        ToolbarItemGroup(placement: .primaryAction) {
                            if !showAddGames {
                                if let bottle = state.defaultSteamBottle {
                                    if state.otherSteamBottles.isEmpty {
                                        Button(state.steamLauncherTitle(in: bottle)) { state.showSteam(in: bottle) }
                                            .disabled(state.busy)
                                            .help(state.steamLauncherTitle(in: bottle))
                                    } else {
                                        // A click opens the default environment's Steam as before, the arrow lists the others.
                                        Menu {
                                            ForEach(state.otherSteamBottles, id: \.name) { b in
                                                Button(b.name) { state.showSteam(in: b) }
                                            }
                                        } label: {
                                            Text(state.steamLauncherTitle(in: bottle))
                                        } primaryAction: {
                                            state.showSteam(in: bottle)
                                        }
                                        .disabled(state.busy)
                                        .help(String(format: L("%@ in '%@'. The arrow opens Steam in another environment."), state.steamLauncherTitle(in: bottle), bottle.name))
                                    }
                                }
                                Button { showAddGames = true } label: {
                                    Label(L("Add games"), systemImage: "plus")
                                }
                                .disabled(state.busy || state.bottles.isEmpty)
                            }
                        }
                        ToolbarItem(placement: .automatic) {
                            if !showAddGames {
                                SettingsLink { Label(L("Settings"), systemImage: "gearshape") }
                            }
                        }
                    }
            }
        }
    }
    private var crashTitle: String {
        guard let s = state.crashSuggestion else { return "" }
        return s.seconds < 2 ? String(format: L("%@ quit right away"), s.program) : String(format: L("%@ quit after %d seconds"), s.program, s.seconds)
    }
}

private func homeMoveAskMessage(to target: URL, from source: URL) -> String {
    let copy = String(format: L("Engines, environments and downloads copy to %@, get checked, and are then removed from %@. Highball relaunches when it is done. Nothing is removed until the copy checks out."), target.path, source.path)
    guard let warning = HighballPaths.locationWarning(target) else { return copy }
    return L(warning) + "\n\n" + copy
}

// The main window's dialogs, one function each. Chained in `body` they were a single
// expression that Xcode 16's type checker gave up on ("unable to type-check this expression
// in reasonable time", CI and the nightly E2E on 2026-09-08) while Xcode 26 took it fine.
private extension View {
    @MainActor func runDroppedDialog(_ state: AppState, target: Bottle?) -> some View {
        self.sheet(isPresented: .init(get: { state.pendingRun != nil }, set: { if !$0 { state.pendingRun = nil; state.pendingRunBottle = nil } })) {
            RunProgramSheet(initial: target?.name)
        }
    }
    @MainActor func d3dMetalAsk(_ state: AppState) -> some View {
        // Asked at the first game that needs it, never at install (UX plan §3.5). Nothing
        // downloads: D3DMetal is already inside the engine and accepting flips a flag.
        self.alert(String(format: L("%@ needs Apple's DirectX 12 support"), state.pendingD3DMetal?.item.title ?? ""),
               isPresented: .init(get: { state.pendingD3DMetal != nil }, set: { if !$0 { state.pendingD3DMetal = nil } }),
               presenting: state.pendingD3DMetal) { pending in
            Button(L("Turn it on and play")) { state.enableD3DMetalAndPlay() }
            if let other = GamePageCopy.otherWorkingRenderer(state.gameDB.entry(for: pending.item)) {
                Button(String(format: L("Play with %@"), GamePageCopy.plainName(other))) { state.playPendingD3DMetal(with: other) }
            } else if state.gameDB.entry(for: pending.item)?.effectiveRenderer() != .d3dmetal {
                // The ask came from the environment's setting, not a row that needs D3DMetal:
                // the default mode is a real way out (#61 had none short of a new bottle).
                Button(String(format: L("Play with %@"), GamePageCopy.plainName(.dxmt))) { state.playPendingD3DMetal(with: .dxmt) }
            }
            Button(L("Read Apple's licence")) {
                state.licenseEngine = pending.engine
                state.pendingD3DMetal = nil
                state.loadGPTKLicense(); state.showGPTKLicense = true
            }
            Button(L("Not now"), role: .cancel) { state.pendingD3DMetal = nil }
        } message: { pending in
            let entry = state.gameDB.entry(for: pending.item)
            Text(GamePageCopy.d3dMetalAsk(title: pending.item.title, entry: entry,
                                          recipeRenderer: pending.bottle.settings.launchRenderer(for: entry)))
        }
    }
    @MainActor func engineAsk(_ state: AppState) -> some View {
        self.alert(state.pendingEngine.map { GamePageCopy.engineAskTitle(recipe: $0.recipe, manifest: $0.manifest,
                                                                         current: state.installedManifest(for: $0.bottle),
                                                                         existing: $0.fit.flatMap(state.installedManifest(for:))) } ?? "",
               isPresented: .init(get: { state.pendingEngine != nil }, set: { if !$0 { state.pendingEngine = nil } }),
               presenting: state.pendingEngine) { pending in
            // With other programs installed here, a new environment is the safe choice and comes
            // first (highball#262); for an environment holding only this game, moving it is. An
            // environment already on that engine comes before both and replaces the move: Play
            // again after "New environment" must not make a second one (highball-db#318).
            let others = state.otherProgramCount(in: pending.bottle, besides: pending.recipe)
            if let fit = pending.fit, let item = pending.item {
                Button(String(format: L("Use '%@'"), fit.name)) { state.useEnvironment(fit, for: pending.recipe, item: item) }
                Button(String(format: L("New environment for %@"), pending.recipe.title)) { state.createEnvironment(for: pending.recipe, on: pending.manifest, item: pending.item) }
                Button(L("Not now"), role: .cancel) { state.pendingEngine = nil }
            } else if !state.canMove(pending.bottle, to: pending.manifest) {
                Button(String(format: L("New environment for %@"), pending.recipe.title)) { state.createEnvironment(for: pending.recipe, on: pending.manifest, item: pending.item) }
                Button(L("Not now"), role: .cancel) { state.pendingEngine = nil }
            } else if others > 0 {
                Button(String(format: L("New environment for %@"), pending.recipe.title)) { state.createEnvironment(for: pending.recipe, on: pending.manifest, item: pending.item) }
                Button(L("Move this environment")) { state.moveEnvironment(for: pending.recipe, bottle: pending.bottle, to: pending.manifest) }
                Button(L("Not now"), role: .cancel) { state.pendingEngine = nil }
            } else {
                Button(L("Move this environment")) { state.moveEnvironment(for: pending.recipe, bottle: pending.bottle, to: pending.manifest) }
                Button(String(format: L("New environment for %@"), pending.recipe.title)) { state.createEnvironment(for: pending.recipe, on: pending.manifest, item: pending.item) }
                Button(L("Not now"), role: .cancel) { state.pendingEngine = nil }
            }
        } message: { pending in
            Text(GamePageCopy.engineAsk(recipe: pending.recipe, manifest: pending.manifest, installed: state.engines.contains { $0.id == pending.manifest.id },
                                        others: state.otherProgramCount(in: pending.bottle, besides: pending.recipe),
                                        existing: pending.fit.map { ($0.name, pending.item?.otherBottles.contains($0.name) == true) },
                                        canMove: state.canMove(pending.bottle, to: pending.manifest),
                                        carriesGame: state.canCarryGame(pending.item, from: pending.bottle),
                                        current: state.installedManifest(for: pending.bottle),
                                        existingEngine: pending.fit.flatMap(state.installedManifest(for:))))
        }
    }
    /// A game whose recipe pins a preview engine this Mac does not see yet (AppState.previewOffer).
    @MainActor func previewAsk(_ state: AppState) -> some View {
        self.alert(state.pendingPreview.map { String(format: L("%@ runs on a preview engine"), $0.recipe.title) } ?? "",
                   isPresented: .init(get: { state.pendingPreview != nil }, set: { if !$0 { state.pendingPreview = nil } }),
                   presenting: state.pendingPreview) { _ in
            Button(L("Use the preview engine")) { state.acceptPreview() }
            Button(L("Play without it")) { state.playWithoutPreview() }
            Button(L("Not now"), role: .cancel) { state.pendingPreview = nil }
        } message: { pending in
            Text(GamePageCopy.previewAsk(recipe: pending.recipe, manifest: pending.manifest))
        }
    }
    /// A game whose recipe's engine needs a newer macOS than this Mac runs (AppState.pendingMacOS).
    @MainActor func macOSAsk(_ state: AppState) -> some View {
        self.alert(state.pendingMacOS.map { String(format: L("%@ needs macOS %@"), $0.recipe.title, $0.floor) } ?? "",
                   isPresented: .init(get: { state.pendingMacOS != nil }, set: { if !$0 { state.pendingMacOS = nil } }),
                   presenting: state.pendingMacOS) { _ in
            Button(L("Play without it")) { state.playWithoutMacOSFix() }
            Button(L("Not now"), role: .cancel) { state.pendingMacOS = nil }
        } message: { pending in
            Text(GamePageCopy.macOSAsk(recipe: pending.recipe, floor: pending.floor, current: EngineManifest.currentMacOS))
        }
    }
    /// An environment on an earlier revision of the preview line its game's recipe pins (AppState.pendingPreviewMove).
    @MainActor func previewMoveAsk(_ state: AppState) -> some View {
        self.alert(state.pendingPreviewMove.map { String(format: L("A newer preview engine for %@"), $0.recipe.title) } ?? "",
                   isPresented: .init(get: { state.pendingPreviewMove != nil }, set: { if !$0 { state.pendingPreviewMove = nil } }),
                   presenting: state.pendingPreviewMove) { pending in
            Button(L("Move this environment")) { state.acceptPreviewMove() }
            Button(String(format: L("Play on %@"), GamePageCopy.revisionName(pending.current))) { state.playWithoutPreviewMove() }
            Button(L("Not now"), role: .cancel) { state.pendingPreviewMove = nil }
        } message: { pending in
            Text(GamePageCopy.previewMoveAsk(recipe: pending.recipe, current: pending.current, manifest: pending.manifest,
                                             installed: state.engines.contains { $0.id == pending.manifest.id }))
        }
    }

    @MainActor func updateAsk(_ state: AppState) -> some View {
        self.alert(state.pendingUpdate.map { String(format: L("%@ needs a newer Highball"), $0.recipe.title) } ?? "",
               isPresented: .init(get: { state.pendingUpdate != nil }, set: { if !$0 { state.pendingUpdate = nil } }),
               presenting: state.pendingUpdate) { pending in
            Button(L("Check for Updates…")) {
                state.pendingUpdate = nil
                (NSApp.delegate as? AppDelegate)?.updaterController.updater.checkForUpdates()
            }
            if pending.play != nil {
                Button(L("Play without the fix")) { state.playWithoutTheFix() }
            }
            Button(L("Not now"), role: .cancel) { state.pendingUpdate = nil }
        } message: { pending in
            Text(GamePageCopy.updateAsk(recipe: pending.recipe, engineID: pending.engineID, canPlay: pending.play != nil))
        }
    }
    @MainActor func epicGameUpdateAsk(_ state: AppState) -> some View {
        self.alert(state.pendingEpicUpdate.map { String(format: L("Before playing %@"), $0.title) } ?? "",
                   isPresented: .init(get: { state.pendingEpicUpdate != nil }, set: { if !$0 { state.pendingEpicUpdate = nil } }),
                   presenting: state.pendingEpicUpdate) { prompt in
            if case .available = prompt.status {
                Button(L("Update and Play")) { state.resolveEpicUpdate(.update) }
            } else {
                Button(L("Try again")) { state.resolveEpicUpdate(.check) }
            }
            if prompt.status.canPlayInstalled {
                Button(L("Play without updating")) { state.resolveEpicUpdate(.playInstalled) }
            }
            Button(L("Cancel"), role: .cancel) { state.pendingEpicUpdate = nil }
        } message: { prompt in
            switch prompt.status {
            case let .available(installed, latest, true):
                Text(String(format: L("Installed version: %@\nAvailable version: %@\n\nUpdate now or play the installed version."), installed, latest))
            case .available:
                Text(L("This installation has an unfinished update or needs repair. Finish the update before playing."))
            case .unavailable(_, true):
                Text(L("Highball couldn't check Epic for updates. Try again, or play the installed version."))
            default:
                Text(L("Highball couldn't check Epic for updates, and this installation needs an update or repair before it can start. Try again."))
            }
        }
    }

    /// Epic keeps one build per game: switching to the Mac one removes the Windows one once the
    /// Mac one is in (EpicBuildSwitch), and removing the Mac one means downloading it again to play it. A GOG Mac build goes to
    /// the Trash only once the player has seen what goes.
    @MainActor func macVersionAsks(_ state: AppState) -> some View {
        self.alert(state.pendingEpicMacSwitch.map { String(format: L("Switch %@ to the Mac version?"), $0.title) } ?? "",
                   isPresented: .init(get: { state.pendingEpicMacSwitch != nil }, set: { if !$0 { state.pendingEpicMacSwitch = nil } }),
                   presenting: state.pendingEpicMacSwitch) { item in
            Button(L("Switch to the Mac version")) { state.pendingEpicMacSwitch = nil; state.epicInstallMac(item, replacingWindows: true) }
            Button(L("Cancel"), role: .cancel) { state.pendingEpicMacSwitch = nil }
        } message: { _ in
            Text(L("Epic keeps one version of a game installed at a time, so the Mac version downloads and the Windows version is removed once it is in. Stop the download, or should it fail, and the Windows version stays. Only the files Epic installed for the old version are removed: saves and settings the game keeps in its folder stay, and so do your Highball settings for the game."))
        }
        .alert(state.pendingEpicWindowsSwitch.map { String(format: L("Switch %@ to the Windows version?"), $0.title) } ?? "",
               isPresented: .init(get: { state.pendingEpicWindowsSwitch != nil }, set: { if !$0 { state.pendingEpicWindowsSwitch = nil } }),
               presenting: state.pendingEpicWindowsSwitch) { item in
            Button(L("Switch to the Windows version")) { state.pendingEpicWindowsSwitch = nil; state.epicSwitchToWindows(item) }
            Button(L("Cancel"), role: .cancel) { state.pendingEpicWindowsSwitch = nil }
        } message: { _ in
            Text(L("Epic keeps one version of a game installed at a time, so the Windows version downloads into your environment and the Mac version is removed once it is in. Stop the download, or should it fail, and the Mac version stays. Only the files Epic installed for the old version are removed: saves and settings the game keeps in its folder stay."))
        }
        .alert(state.pendingEpicMacUninstall.map { String(format: L("Remove the Mac version of %@?"), $0.title) } ?? "",
               isPresented: .init(get: { state.pendingEpicMacUninstall != nil }, set: { if !$0 { state.pendingEpicMacUninstall = nil } }),
               presenting: state.pendingEpicMacUninstall) { item in
            Button(L("Remove"), role: .destructive) { state.pendingEpicMacUninstall = nil; state.epicUninstallMac(item) }
            Button(L("Cancel"), role: .cancel) { state.pendingEpicMacUninstall = nil }
        } message: { _ in
            Text(L("Epic removes its files. Playing it again means downloading it again."))
        }
        .alert(state.pendingGOGMacTrash.map { String(format: L("Move the Mac version of %@ to the Trash?"), $0.title) } ?? "",
               isPresented: .init(get: { state.pendingGOGMacTrash != nil }, set: { if !$0 { state.pendingGOGMacTrash = nil } }),
               presenting: state.pendingGOGMacTrash) { item in
            if state.gogMacTrashTarget(for: item) != nil {
                Button(L("Move to the Trash"), role: .destructive) { state.pendingGOGMacTrash = nil; state.gogTrashMac(item) }
            }
            Button(L("Cancel"), role: .cancel) { state.pendingGOGMacTrash = nil }
        } message: { item in
            if let target = state.gogMacTrashTarget(for: item) {
                Text(String(format: L("%@ goes to the Trash, where you can still put it back."), target.path))
            } else {
                Text(L("Highball could not tell which folder is this game's alone, so it leaves the files where they are."))
            }
        }
    }

    @MainActor func uninstallAsk(_ state: AppState) -> some View {
        self.alert(state.pendingUninstall.map { String(format: L("Remove %@?"), $0.item.title) } ?? "",
               isPresented: .init(get: { state.pendingUninstall != nil }, set: { if !$0 { state.pendingUninstall = nil } }),
               presenting: state.pendingUninstall) { pending in
            switch pending.route {
            case .gog, .epic:
                // Keeping the saves is the answer Return gives.
                Button(L("Keep save data")) { state.uninstallConfirmed() }.keyboardShortcut(.defaultAction)
                Button(L("Delete save data too"), role: .destructive) { state.uninstallConfirmed(deleteSaves: true) }
            default:
                if Uninstall.isActionable(pending.route) {
                    Button(L("Remove"), role: .destructive) { state.uninstallConfirmed() }
                }
            }
            Button(L("Cancel"), role: .cancel) { state.pendingUninstall = nil }
        } message: { pending in
            Text(Uninstall.confirmation(route: pending.route, sizeOnDisk: pending.item.sizeOnDisk, language: L10n.currentLanguage))
        }
    }

    /// Both this Mac's saves and GOG's changed since the last sync (GOGSaves): nothing moved, and
    /// the player picks the copy that wins. Before Play the launch waits for this answer.
    @MainActor func gogSaveConflictAsk(_ state: AppState) -> some View {
        self.alert(state.gogSaveConflict.map { String(format: L("Which %@ saves should win?"), $0.title) } ?? "",
                   isPresented: .init(get: { state.gogSaveConflict != nil }, set: { if !$0 { state.resolveGOGSaveConflict(.skip) } }),
                   presenting: state.gogSaveConflict) { _ in
            Button(state.gogSaveConflict?.epic == true ? L("Use Epic's cloud saves") : L("Use GOG's cloud saves")) { state.resolveGOGSaveConflict(.useCloud) }
            Button(L("Keep this Mac's saves")) { state.resolveGOGSaveConflict(.keepMac) }
            Button(L("Decide later"), role: .cancel) { state.resolveGOGSaveConflict(.skip) }
        } message: { conflict in
            Text(conflict.epic ? Self.epicSaveConflictMessage(beforePlay: conflict.beforePlay, firstSync: conflict.firstSync, backups: EpicSaves(store: state.epicStore).backups.root)
                               : Self.saveConflictMessage(beforePlay: conflict.beforePlay, backups: GOGSaves(store: state.gogStore).backupsDir))
        }
    }

    /// An uninstall kept this game's saves, and it is installed again: offered once per install.
    @MainActor func gogPutBackSavesAsk(_ state: AppState) -> some View {
        self.alert(state.gogSavesToPutBack.map { String(format: L("Put back your saves from %@?"),
                                                        $0.kept.date.formatted(date: .abbreviated, time: .omitted)) } ?? "",
               // The buttons answer (Escape is Not now); the dismissal that follows must not answer
               // the next game's question, which an answer may already have raised.
               isPresented: .init(get: { state.gogSavesToPutBack != nil }, set: { _ in }),
               presenting: state.gogSavesToPutBack) { _ in
            Button(L("Put them back")) { state.gogPutBackSaves(.putBack) }.keyboardShortcut(.defaultAction)
            Button(L("Not now"), role: .cancel) { state.gogPutBackSaves(.notNow) }
            Button(L("Don't ask again")) { state.gogPutBackSaves(.dontAskAgain) }
        } message: { pending in
            Text(String(format: L("Highball kept %@'s saves when it was removed. Put them back copies them into the game's folder; anything already there is copied to save-backups first. Not now asks again the next time Highball starts."), pending.title))
        }
    }

    /// An uninstall kept this Epic game's saves, and it is installed again: offered once per install.
    @MainActor func epicPutBackSavesAsk(_ state: AppState) -> some View {
        self.alert(state.epicSavesToPutBack.map { String(format: L("Put back your saves from %@?"),
                                                         $0.kept.date.formatted(date: .abbreviated, time: .omitted)) } ?? "",
               // As GOG's: the buttons answer, the dismissal never answers the next game's question.
               isPresented: .init(get: { state.epicSavesToPutBack != nil }, set: { _ in }),
               presenting: state.epicSavesToPutBack) { _ in
            Button(L("Put them back")) { state.epicPutBackSaves(.putBack) }.keyboardShortcut(.defaultAction)
            Button(L("Not now"), role: .cancel) { state.epicPutBackSaves(.notNow) }
            Button(L("Don't ask again")) { state.epicPutBackSaves(.dontAskAgain) }
        } message: { pending in
            Text(String(format: L("Highball kept %@'s saves when it was removed. Put them back copies them to where they were; anything already there is copied to save-backups first. Not now asks again the next time Highball starts."), pending.title))
        }
    }

    /// Some of a game's saves can't be backed up before it is removed (GOG unreachable, or saves
    /// kept directly in the game's folder). Nothing is removed unless the player agrees.
    @MainActor func gogRemovalWithoutBackupAsk(_ state: AppState) -> some View {
        self.alert(state.gogRemovalWithoutBackup.map { String(format: L("Remove %@ without a copy of every save?"), $0.title) } ?? "",
               isPresented: .init(get: { state.gogRemovalWithoutBackup != nil }, set: { if !$0 { state.gogRemovalWithoutBackup = nil } }),
               presenting: state.gogRemovalWithoutBackup) { _ in
            Button(L("Remove anyway"), role: .destructive) { state.gogRemoveWithoutBackup() }
            Button(L("Cancel"), role: .cancel) { state.gogRemovalWithoutBackup = nil }
        } message: { pending in
            Text(Self.removalWithoutBackupMessage(pending))
        }
    }

    /// What is and isn't copied first, in the case the removal is in.
    static func removalWithoutBackupMessage(_ pending: AppState.GOGRemovalWithoutBackup) -> String {
        switch (pending.plan == nil, pending.gameFolderUncopied) {
        case (true, false):
            String(format: L("Highball couldn't reach GOG to find out where %@ keeps its saves, so the save folders GOG names inside the game's folder are deleted with it. Files the game changed in its folder since you first played it are still copied to save-backups first, and saves already in GOG's cloud are not affected. To keep every save, cancel and try again once GOG can be reached."), pending.title)
        case (false, false):
            String(format: L("GOG says %@ keeps some of its saves directly in the game's folder, which Highball can't copy as one save folder. Files the game changed in its folder since you first played it are still copied to save-backups first, along with its other save folders, and saves already in GOG's cloud are not affected."), pending.title)
        case (true, true):
            String(format: L("Highball couldn't reach GOG to find out where %@ keeps its saves, and can't tell which files in the game's folder the game wrote, because nothing records when it was installed. So nothing in the game's folder is copied first, and saves there are deleted with it. Saves already in GOG's cloud are not affected. To keep its save folders, cancel and try again once GOG can be reached."), pending.title)
        case (false, true):
            String(format: L("Highball can't tell which files in %@'s folder the game wrote, because nothing records when it was installed. Only the save folders GOG names are copied to save-backups first; any other save the game kept in its folder is deleted with it. Saves already in GOG's cloud are not affected."), pending.title)
        }
    }

    /// For an Epic game (EpicSaves). Each choice says what it replaces; the Mac's saves are
    /// backed up before Epic's replace them.
    static func epicSaveConflictMessage(beforePlay: Bool, firstSync: Bool, backups: URL) -> String {
        let situation = firstSync
            ? L("This Mac and Epic's cloud both have saves for this game, and Highball hasn't synced them before, so it can't tell which to keep. Nothing was copied or replaced.")
            : L("The saves on this Mac and the ones in Epic's cloud have both changed since they were last synced. Nothing was copied or replaced.")
        let decideLater = beforePlay ? L("Decide later plays with this Mac's saves and doesn't upload them afterwards; Highball asks again next time.")
                                     : L("Decide later leaves both as they are; Highball asks again next time you play.")
        return [situation,
                String(format: L("Use Epic's cloud saves replaces this Mac's, after backing them up to %@. Keep this Mac's saves uploads them as Epic's newest save, which your other devices then download."),
                       (backups.path as NSString).abbreviatingWithTildeInPath),
                decideLater].joined(separator: " ")
    }

    /// Nothing tells the files an Epic game wrote in its folder from legendary's, so Keep can't
    /// copy them. Nothing is removed unless the player agrees.
    @MainActor func epicRemovalWithoutCopyAsk(_ state: AppState) -> some View {
        self.alert(state.epicRemovalWithoutCopy.map { String(format: L("Remove %@ without a copy of its folder?"), $0.title) } ?? "",
                   isPresented: .init(get: { state.epicRemovalWithoutCopy != nil }, set: { if !$0 { state.epicRemovalWithoutCopy = nil } }),
                   presenting: state.epicRemovalWithoutCopy) { _ in
            Button(L("Remove anyway"), role: .destructive) { state.epicRemoveWithoutCopy() }
            Button(L("Cancel"), role: .cancel) { state.epicRemovalWithoutCopy = nil }
        } message: { pending in
            Text(String(format: L("Highball can't tell which files in %@'s folder the game wrote: the Epic tools have no file list for it, and it was installed before Highball kept a record of installs. Its save folder is copied to save-backups first when Highball can find it, but any other save the game kept in its folder is deleted with it. Saves in Epic's cloud are not affected."), pending.title))
        }
    }

    /// Each choice says what it replaces and that a backup is made first (GOGSaves backups).
    static func saveConflictMessage(beforePlay: Bool, backups: URL) -> String {
        let decideLater = beforePlay ? L("Decide later plays with this Mac's saves and leaves the cloud alone.")
                                     : L("Decide later leaves both as they are until the next time you play.")
        return [L("The saves on this Mac and the ones in GOG's cloud have both changed since they were last synced, or haven't been synced from this install yet, so neither was copied."),
                String(format: L("Use GOG's cloud saves replaces this Mac's; Keep this Mac's saves replaces the cloud's. Either way, a copy of what gets replaced is kept first, in %@."),
                       (backups.path as NSString).abbreviatingWithTildeInPath),
                decideLater].joined(separator: " ")
    }

    @MainActor func rendererTrialAsk(_ state: AppState) -> some View {
        self.alert(state.rendererTrial.map { String(format: L("Try %@ for %@ next time?"), GamePageCopy.plainName($0.next), $0.title) } ?? "",
               isPresented: .init(get: { state.rendererTrial != nil }, set: { if !$0 { state.rendererTrial = nil } }),
               presenting: state.rendererTrial) { trial in
            Button(String(format: L("Use %@ for this game"), GamePageCopy.plainName(trial.next))) { state.acceptRendererTrial() }
            Button(L("Report how it went…")) {
                state.rendererTrial = nil
                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
                Task.detached { let url = BugReport.url(version: version); await MainActor.run { NSWorkspace.shared.open(url) } }
            }
            Button(L("Not now"), role: .cancel) { state.rendererTrial = nil }
        } message: { trial in
            Text(String(format: L("It ran with %@. Another mode often suits a game better on this Mac, and old DirectX 9 games in particular do badly on Wine's own Direct3D. This changes the mode for this game only; the environment keeps its own. Undo it any time under Game settings on the game's page."), GamePageCopy.plainName(trial.current)))
        }
    }
    /// The offer that follows a "had problems" on a game whose log shows a fullscreen mode
    /// change the Mac never made (highball#67, #103): the window in the corner, the mouse
    /// landing elsewhere. One click, this game only.
    @MainActor func modesetTrialAsk(_ state: AppState) -> some View {
        self.alert(state.modesetTrial.map { String(format: L("Scale %@ to the screen next time?"), $0.title) } ?? "",
               isPresented: .init(get: { state.modesetTrial != nil }, set: { if !$0 { state.modesetTrial = nil } }),
               presenting: state.modesetTrial) { _ in
            Button(L("Scale it to the screen")) { state.acceptModesetTrial() }
            Button(L("Not now"), role: .cancel) { state.modesetTrial = nil }
        } message: { _ in
            Text(L("Its last run asked Windows for a fullscreen size this Mac did not switch to. That is what leaves a game small in a corner, or with the mouse landing away from what it draws. Highball can have Wine report the change as done and scale the game to the screen instead. This game only; undo it under Game settings on its page."))
        }
    }

    @MainActor func homeMoveAsk(_ state: AppState) -> some View {
        self.alert(state.pendingHome.map { String(format: L("Move Highball's data to %@?"), $0.lastPathComponent) } ?? "",
               isPresented: .init(get: { state.pendingHome != nil }, set: { if !$0 { state.pendingHome = nil } }),
               presenting: state.pendingHome) { target in
            Button(L("Move now")) { state.moveHome(to: target) }
            Button(L("Cancel"), role: .cancel) { state.pendingHome = nil }
        } message: { target in
            Text(homeMoveAskMessage(to: target, from: state.paths.home))
        }
    }
    @MainActor func errorAlert(_ state: AppState) -> some View {
        // A partial delete succeeded — the bottle is gone and the name is free — so framing it as
        // a failure, with an invitation to file a bug, misreads what happened. Same alert, honest
        // title, and no Report button for something that is not a problem to report.
        self.alert(state.errorIsPartialSuccess ? L("Some files couldn't be removed") : (state.errorRecovery.map { L($0.headline) } ?? L("Something went wrong")),
               isPresented: .init(
            get: { state.errorMessage != nil },
            set: { if !$0 { state.errorMessage = nil } })) {
            // One button that does the next thing, when the failure has one (UX plan §3.6).
            if let r = state.errorRecovery, let title = r.actionTitle, !state.errorIsPartialSuccess {
                Button(L(title)) {
                    let retry = state.errorRetry, bottle = state.errorBottle
                    state.errorMessage = nil
                    switch r.action {
                    case .retry: retry?()
                    case .repairBottle: if let bottle { state.repairBottle(bottle) } else { retry?() }
                    case let .reinstallEngine(id): state.reinstallEngine(id)
                    case .none: break
                    }
                }
            }
            Button(L("Details…")) { state.showErrorDetails = true; state.errorMessage = nil }
            if !state.errorIsPartialSuccess {
                Button(L("Report this problem…")) {
                    state.errorMessage = nil
                    NSWorkspace.shared.open(BugReport.url(version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"))
                }
            }
            Button(L("OK"), role: .cancel) { state.errorMessage = nil }
        } message: {
            // The meaning, in words; exit codes, paths and raw output live behind Details.
            Text(state.errorIsPartialSuccess ? (state.errorMessage ?? "") : (state.errorRecovery?.meaning ?? ""))
        }
    }
    @MainActor func crashAlert(_ state: AppState, title: String) -> some View {
        self.alert(title, isPresented: Binding(get: { state.crashSuggestion != nil }, set: { if !$0 { state.crashSuggestion = nil } }),
               presenting: state.crashSuggestion) { s in
            Button(s.itemID == nil ? "Use \(s.renderer.rawValue.uppercased())" : String(format: L("Use %@ for this game"), s.renderer.rawValue.uppercased())) {
                if let itemID = s.itemID {
                    state.setRendererOverride(s.renderer, for: itemID)   // this game only; the environment keeps its mode
                } else if var bottle = state.bottles.first(where: { $0.name == s.bottleName }) {
                    bottle.settings.renderer = s.renderer
                    bottle.settings.rendererExplicit = true   // the user picked it; recipes must not clobber it (#29)
                    state.update(bottle)
                }
            }
            if let alt = s.alternateEngine {
                Button(String(format: L("Try engine %@"), alt.id)) {
                    if let bottle = state.bottles.first(where: { $0.name == s.bottleName }) { state.moveBottle(bottle, to: alt) }
                }
            }
            Button(L("Show the log")) { NSWorkspace.shared.open(URL(fileURLWithPath: s.logPath)) }
            Button(L("Keep current"), role: .cancel) {}
        } message: { s in
            // What was detected, then what it usually means, then the one next thing. No path
            // on this surface: the log is one click away (UX plan §3.6).
            let seen = String(format: L("It was running with %@ and quit after %d seconds without an error the app could read."),
                              s.current.rawValue.uppercased(), s.seconds)
            let next = s.alternateEngine.map { alt in
                String(format: L("That usually means the graphics mode doesn't suit it on this Mac. Highball can switch this bottle to %@, or move it to engine %@."),
                       s.renderer.rawValue.uppercased(), alt.id)
            } ?? String(format: L("That usually means the graphics mode doesn't suit it on this Mac. Highball can switch this bottle to %@."),
                        s.renderer.rawValue.uppercased())
            Text(seen + " " + next)
        }
    }
}

struct CreateBottleSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var installSteam = true
    @State private var engineID: String?
    @State private var showChooser = false
    @State private var attempted = false
    let sourceEnvironment: String?

    init(engineID: String? = nil, suggestedName: String = "play", sourceEnvironment: String? = nil) {
        _name = State(initialValue: suggestedName)
        _engineID = State(initialValue: engineID)
        self.sourceEnvironment = sourceEnvironment
    }

    var body: some View {
        let id = engineID ?? state.defaultEngine?.id
        let choices = state.engineChoices(selectedID: id)
        let selected = choices.first { $0.id == id }
        VStack(alignment: .leading, spacing: 16) {
            Text(L("New environment")).font(.title2.bold())
            TextField(L("Name"), text: $name).textFieldStyle(.roundedBorder).disabled(state.busy)
            if let problem = nameProblem, !name.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(L(problem)).font(.caption).foregroundStyle(.orange)
            }
            GroupBox(L("Engine")) {
                VStack(alignment: .leading, spacing: 10) {
                    EngineSummary(choice: selected, isDefault: id == state.defaultEngine?.id)
                    // With no engine installed there is nothing to change from, and the chooser
                    // needs a starting selection: setup in the main window installs the first one.
                    if id != nil {
                        if choices.contains(where: { $0.id != id && $0.selectable }) {
                            Button(L("Change…")) { showChooser = true }
                        } else {
                            Text(L("No other engines are available for this Mac.")).font(.caption).foregroundStyle(.secondary)
                            Button(L("Choose an engine…")) { showChooser = true }
                        }
                    }
                    if selected?.installed == false, selected?.missing == false {
                        Text(L("Downloads before setup")).font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
            Text(L("You can change engine builds later. Moving between Rosetta and native Apple silicon requires a new environment."))
                .font(.caption).foregroundStyle(.secondary)
            if let sourceEnvironment {
                Text(String(format: L("This creates a separate environment. Games, saves, settings and Steam sign-in stay in ‘%@’."), sourceEnvironment))
                    .font(.callout).foregroundStyle(HB.amber)
            }
            Toggle(L("Install Steam in it (recommended)"), isOn: $installSteam).disabled(state.busy)
            Text(L("An environment is an isolated Windows install. First boot takes about 90 seconds; installing Steam adds a download and a slow one-time client update."))
                .font(.callout).foregroundStyle(.secondary)
            if state.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L(state.busyTitle)).font(.caption)
                    Spacer()
                    if let stop = state.busyStop { Button(stop.label) { state.stopBusy() } }
                }
            } else if attempted, state.errorMessage != nil {
                Text(state.errorRecovery.map { L($0.meaning) } ?? L("Something went wrong"))
                    .font(.callout).foregroundStyle(HB.bad)
                if let retry = state.errorRetry {
                    Button(L("Retry")) { state.errorMessage = nil; retry() }
                }
            }
            HStack {
                Spacer()
                Button(state.busy ? L("Hide") : L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(state.busy ? L("Working…") : selected?.installed == false ? L("Download & create") : L("Create")) {
                    guard let id else { return }
                    attempted = true
                    state.errorMessage = nil
                    state.createBottle(name: name, recipeID: installSteam ? "steam" : nil, engineID: id) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(nameProblem != nil || state.busy || selected?.selectable != true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 520)
        .onAppear { if engineID == nil { engineID = state.defaultEngine?.id } }
        .onChange(of: name) { _, _ in attempted = false }
        .onChange(of: engineID) { _, _ in attempted = false }
        .onChange(of: installSteam) { _, _ in attempted = false }
        .sheet(isPresented: $showChooser) {
            if let id { EngineChooser(selectionID: id) { engineID = $0 } }
        }
    }

    private var nameProblem: String? {
        if let problem = BottleStore.nameProblem(name) { return problem }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if state.bottles.contains(where: { $0.name == trimmed }) || state.damagedBottles.contains(where: { $0.name == trimmed }) {
            return "An environment with this name already exists."
        }
        return nil
    }
}

/// What runs a Windows program opened from the Finder, the File menu or a drop, and where: the
/// environment it was dropped on or the default one first, any other one picked here. A program
/// double clicked in the Finder always went to the default environment, and the only way to run it
/// elsewhere was to drag it onto that environment's page (highball#754).
struct RunProgramSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var bottleName: String

    init(initial: String?) { _bottleName = State(initialValue: initial ?? "") }

    var body: some View {
        let target = state.bottles.first { $0.name == bottleName } ?? state.defaultBottle
        VStack(alignment: .leading, spacing: 14) {
            Text(String(format: L("Run %@?"), state.pendingRun?.lastPathComponent ?? "")).font(.title3.bold())
            if state.bottles.count > 1 {
                Picker(L("Environment"), selection: Binding(get: { target?.name ?? "" }, set: { bottleName = $0 })) {
                    ForEach(state.bottles, id: \.name) { Text(verbatim: $0.name).tag($0.name) }
                }
                .frame(width: 360)
            } else if let target {
                Text(String(format: L("In the environment '%@'."), target.name)).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { close() }.keyboardShortcut(.cancelAction)
                Button(L("Run and add to Programs")) { run(in: target, andPin: true) }
                Button(L("Run")) { run(in: target, andPin: false) }.keyboardShortcut(.defaultAction)
            }
            .disabled(target == nil)
        }
        .padding(24)
    }

    private func run(in bottle: Bottle?, andPin: Bool) {
        if let url = state.pendingRun, let bottle { state.runDropped(url, in: bottle, andPin: andPin) }
        close()
    }

    private func close() {
        state.pendingRun = nil; state.pendingRunBottle = nil
        dismiss()
    }
}

struct LogSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if state.busy {
                    ProgressView().controlSize(.small)
                } else if state.doneState != nil {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Text(state.busy ? state.busyTitle : (state.doneState?.title ?? L("Done"))).font(.headline)
                Spacer()
                if state.canSkipEpicUpdateCheck {
                    Button(L("Play without updating")) { state.skipEpicUpdateCheck(); dismiss() }
                }
                Button(state.busy ? "Hide" : "Close") { dismiss() }
            }
            if !state.stage.isEmpty {
                Label(state.stage, systemImage: "clock")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            // Recipe-declared expectation for the current step ("takes 20–40 min, looks idle").
            // Shown while the step runs, so nobody has to guess whether it froze (#31).
            if state.busy, !state.stageHint.isEmpty {
                Label(state.stageHint, systemImage: "hourglass")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if state.busy, let started = state.busyStartedAt {
                TimelineView(.periodic(from: .now, by: 15)) { ctx in
                    let mins = Int(ctx.date.timeIntervalSince(started) / 60)
                    let elapsed = mins < 1 ? L("just started") : String(format: L("running for %d min"), mins)
                    let liveness: String = {
                        guard let last = state.lastOutputAt else { return "" }
                        let quiet = ctx.date.timeIntervalSince(last)
                        if quiet < 90 { return " · " + L("active") }
                        // Quiet is expected during hinted-slow steps; the hint already explains it.
                        return state.stageHint.isEmpty ? " · " + L("quiet — can be normal, see Details") : ""
                    }()
                    Text(elapsed + (state.busyExpected.map { " · " + $0 } ?? "") + liveness)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !state.busy, let done = state.doneState, let ctaTitle = done.ctaTitle {
                Button(ctaTitle) { dismiss(); done.cta?() }
                    .buttonStyle(.borderedProminent)
            }
            // The output shows at once, at a fixed height. This sheet is what the strip's Details
            // opens, and a second Details inside it, which grew the sheet when opened, left the
            // sheet blank on macOS 27 (highball#842).
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(state.logLines.enumerated()), id: \.offset) { i, line in
                            Text(line).font(.system(size: 11, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(i)
                        }
                    }
                }
                .onAppear { proxy.scrollTo(max(0, state.logLines.count - 1)) }
                .onChange(of: state.logLines.count) { _, n in proxy.scrollTo(max(0, n - 1)) }
                .frame(height: 240)
                .background(.quaternary.opacity(0.4))
            }
            .frame(width: 620)
        }
        .padding(16)
    }
}

/// The raw description of a failure: what a report needs, kept off the primary surface.
struct ErrorDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Details")).font(.title3.bold())
            ScrollView {
                Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button(L("Copy")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
                Spacer()
                Button(L("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 320)
    }
}

#if DEBUG
/// One line for a script driving a debug build, in Highball's logs folder.
@MainActor func debugNote(_ logs: URL, _ line: String) {
    let url = logs.appending(path: "debug-hooks.txt")
    let text = "\(Date()) \(line)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
    else { try? text.write(to: url, atomically: true, encoding: .utf8) }
}

/// The questions Play left open, for HB_DEBUG_PLAY's note.
@MainActor func debugAsks(_ state: AppState) -> String {
    "engine ask \(state.pendingEngine.map { "for \($0.manifest.id)" } ?? "not raised"), "
        + "preview ask \(state.pendingPreview.map { "for \($0.manifest.id)" } ?? "not raised"), "
        + "preview move \(state.pendingPreviewMove.map { "from \($0.current.id) to \($0.manifest.id)" } ?? "not raised"), "
        + "macOS ask \(state.pendingMacOS.map { "for macOS \($0.floor)" } ?? "not raised")"
}
#endif
