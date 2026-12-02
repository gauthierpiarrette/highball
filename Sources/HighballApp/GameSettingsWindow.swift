import SwiftUI
import HighballKit

struct GameSettingsWindow: View {
    static let sceneID = "game-settings"
    @Environment(AppState.self) private var state
    let itemID: String?
    @State private var presenter = UUID()
    @State private var windowNumber: Int?

    private var item: LibraryItem? {
        guard let itemID else { return nil }
        return state.libraryItems.first { $0.id == itemID || $0.pinID?.uuidString == itemID }
    }

    var body: some View {
        let isActive = state.gameSettingsPresenter == presenter
        NavigationStack {
            if let item, let bottle = state.bottles.first(where: { $0.name == item.bottleName }) {
                GameSettingsForm(item: item, bottle: bottle, isActive: isActive)
                    .navigationTitle(String(format: L("%@ Settings"), state.displayTitle(item)))
                    .navigationDestination(for: EnvironmentSettingsDestination.self) { destination in
                        if let environment = state.bottles.first(where: { $0.name == destination.name }) {
                            EnvironmentSettingsPage(bottle: environment)
                        }
                    }
            } else {
                ContentUnavailableView(L("Game unavailable"), systemImage: "gamecontroller")
            }
        }
        .frame(minWidth: 520, minHeight: 420)
        .background(WindowAccessor { window in
            window.isRestorable = false
            if windowNumber != window.windowNumber { windowNumber = window.windowNumber }
            if window.isKeyWindow, state.gameSettingsPresenter != presenter { state.gameSettingsPresenter = presenter }
        })
        .background {
            if isActive { Color.clear.gameActionPrompts(state) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isActive && state.busy { ActivityStrip() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let window = notification.object as? NSWindow, window.sheetParent == nil else { return }
            if window.windowNumber == windowNumber {
                state.gameSettingsPresenter = presenter
            } else if isActive {
                state.gameSettingsPresenter = nil
            }
        }
        .onDisappear {
            if state.gameSettingsPresenter == presenter { state.gameSettingsPresenter = nil }
        }
    }
}

private struct GameSettingsForm: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    let bottle: Bottle
    let isActive: Bool

    private var entry: GameDBEntry? { state.gameDB.entry(for: item) }
    private var busy: Bool { state.busy || state.isRunningNow(item) }
    @State private var showGameVariables = false

    var body: some View {
        Form {
            Section(L("Graphics and display")) {
                if entry?.nativeVulkan == true {
                    LabeledContent(L("Graphics mode"), value: "Vulkan")
                } else if let engine = state.engine(for: bottle) {
                    Picker(L("Graphics mode"), selection: Binding(
                        get: { state.rendererOverride(for: item)?.rawValue ?? "" },
                        set: { state.setRendererOverride(Renderer(rawValue: $0), for: item.id) })) {
                        Text(L("Environment's mode")).tag("")
                        ForEach(Renderer.allCases.filter { $0.availability(in: engine) != .notShipped }, id: \.self) {
                            Text(GamePageCopy.plainName($0)).tag($0.rawValue)
                        }
                    }
                }
                if state.displayModeEmulation(for: item) != nil {
                    Toggle(L("Emulate display mode changes"), isOn: Binding(
                        get: { state.displayModeEmulation(for: item) ?? false },
                        set: { state.setDisplayModeEmulation($0, for: item) }))
                }
                displayPicker
            }
            if [.steam, .epic, .gog].contains(item.source) {
                Section(L("Launch")) {
                    GameLaunchArguments(item: item, isActive: isActive)
                    if let game = state.gogInstalled(item, in: bottle), !game.launchChoices.isEmpty {
                        Picker(L("Launch option"), selection: Binding(
                            get: { state.gogSettings.launchChoice[game.id] ?? -1 },
                            set: { state.gogSetLaunchChoice($0 < 0 ? nil : $0, for: game.id) })) {
                            Text(L("GOG's default")).tag(-1)
                            ForEach(Array(game.launchChoices.enumerated()), id: \.offset) { index, task in
                                Text(verbatim: task.name ?? task.path ?? "").tag(index)
                            }
                        }
                    }
                    if let offer = state.routeOffer(for: item) {
                        Button(String(format: L("Try the %@ engine…"), GamePageCopy.shortEngineName(offer.manifest))) {
                            state.pendingPreview = (offer.recipe, bottle, offer.manifest, item, nil)
                        }
                        .disabled(busy)
                    }
                }
            }
            if let game = state.gogInstalled(item, in: bottle) { gogSection(game) }
            Section(L("Environment")) { environmentControls }
            Section(L("Files and tools")) { fileControls }
        }
        .formStyle(.grouped)
    }

    private var displayPicker: some View {
        let stored = state.displayChoice(for: item) ?? ""
        let monitors = Monitor.connected()
        return Picker(L("Display"), selection: Binding(
            get: { stored }, set: { state.setDisplay($0.isEmpty ? nil : $0, for: item) })) {
            Text(L("Main display")).tag("")
            ForEach(monitors) { Text($0.name).tag($0.id) }
            if !stored.isEmpty, !monitors.contains(where: { $0.id == stored }) {
                Text(L("Disconnected display")).tag(stored)
            }
        }
    }

    private func gogSection(_ game: GOGStore.InstalledGame) -> some View {
        Section("GOG") {
            Toggle(L("Achievements and stats (comet)"), isOn: Binding(
                get: { state.gogSettings.cometOff[game.id] == nil }, set: { state.gogSetComet($0, for: game.id) }))
                .disabled(!state.gogSignedIn)
            Toggle(L("Sync saves with GOG"), isOn: Binding(
                get: { !state.gogSettings.cloudSavesOff.contains(game.id) },
                set: { state.gogSetCloudSaves($0, for: game.id) }))
                .disabled(!state.gogSignedIn)
            if !state.gogSignedIn { Button(L("Connect GOG")) { state.showGOGSignIn = true } }
            if state.gogStore.hasManifest(game) {
                LabeledContent(L("Version")) {
                    if let build = game.buildID { Text(verbatim: build) }
                    Button(L("Update from GOG")) { state.gogUpdate(item) }.disabled(busy)
                }
            }
        }
    }

    @ViewBuilder private var environmentControls: some View {
        LabeledContent(L("Environment")) {
            Text(bottle.name)
            NavigationLink(L("Environment settings…"), value: EnvironmentSettingsDestination(name: bottle.name))
        }
        let offered = state.offeredEngines(for: bottle)
        if offered.count > 1 {
            Picker(L("Environment engine"), selection: Binding(
                get: { bottle.settings.engineID },
                set: { id in
                    if id != bottle.settings.engineID {
                        state.engineTransition = AppState.EngineTransition(bottleName: bottle.name, targetID: id)
                    }
                })) {
                ForEach(offered, id: \.id) { engine in
                    Text(verbatim: engine.missing ? "\(engine.label) (\(L("missing")))"
                         : engine.installed ? engine.label : "\(engine.label) (\(L("download")))").tag(engine.id)
                }
            }
            .disabled(state.busy)
        } else {
            LabeledContent(L("Environment engine"), value: state.engine(for: bottle)?.displayName ?? bottle.settings.engineID)
        }
        if entry?.nativeVulkan != true {
            LabeledContent(L("Environment's mode")) { GraphicsModePicker(bottle: bottle, showsExplanation: false) }
        }
        let canMove = (item.source == .epic && item.installed)
            || (item.source == .pin && state.pin(for: item)?.isOutsideEnvironment == true)
        if canMove && state.bottles.count > 1 {
            Menu(L("Move to…")) {
                ForEach(state.bottles.filter { $0.name != bottle.name }, id: \.name) { other in
                    Button(other.name) {
                        if item.source == .epic { state.moveEpicGame(item, to: other) }
                        else { state.moveProgram(item, to: other) }
                    }
                }
            }
            .disabled(busy)
        }
        ForEach(item.otherBottles, id: \.self) { other in
            LabeledContent(L("Also installed in")) {
                Text(other)
                Button(L("Play there")) { state.play(item.homed(in: other)) }.disabled(busy)
            }
        }
        let scoped = bottle.settings.environment(forGame: entry?.id)
        if !scoped.isEmpty {
            DisclosureGroup(isExpanded: $showGameVariables) {
                ForEach(scoped.keys.sorted(), id: \.self) { key in
                    Text("\(key)=\(scoped[key] ?? "")").font(.callout.monospaced()).textSelection(.enabled)
                }
            } label: {
                ClickableDisclosureLabel(title: L("This game's variables"), isExpanded: $showGameVariables)
            }
        }
    }

    @ViewBuilder private var fileControls: some View {
        if let folder = state.programFolder(for: item) {
            Button(L("Show the game's folder")) { NSWorkspace.shared.open(folder) }
        }
        Button(L("Show the Windows drive")) { NSWorkspace.shared.open(bottle.driveC) }
        if let log = state.lastLaunchLog(for: item) {
            Button(L("Show the last launch log")) { NSWorkspace.shared.open(log) }
        }
        if MacAppStub.existing(for: item.title) != nil {
            Button(L("Remove the Mac app")) { state.removeMacApp(title: item.title) }
        } else if PlayLink.target(for: item) != nil {
            Button(L("Make a Mac app…")) { state.makeMacApp(for: item) }
        }
        if let fix = state.fixRecipe(for: item), item.installed {
            let applied = bottle.settings.recipes.contains(fix.id)
                && fix.artifactsPresent(driveC: bottle.driveC, steamGames: state.gamesByBottle[bottle.name] ?? [])
            Button(String(format: applied ? L("Re-apply the %@ fix") : L("Apply the %@ fix now"), fix.title)) {
                state.applyRecipe(fix.id, to: bottle)
            }
            .disabled(busy)
        }
        if item.installed {
            Button(L("Uninstall…"), role: .destructive) { state.askUninstall(item) }
                .disabled(state.uninstallWaitsFor(item) != nil)
        }
    }
}

private struct GameLaunchArguments: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    let isActive: Bool
    @State private var text = ""
    @State private var loaded = false
    @FocusState private var editing: Bool

    var body: some View {
        TextField(L("Launch arguments"), text: $text, prompt: Text(L("None")))
            .font(.body.monospaced())
            .focused($editing)
            .onAppear {
                text = ArgumentLine.join(state.launchArguments(for: item))
                loaded = true
            }
            .onSubmit(save)
            .onChange(of: editing) { _, value in if !value { save() } }
            .onChange(of: isActive) { _, value in if !value { save() } }
            .onDisappear(perform: save)
    }

    private func save() {
        if loaded { state.setLaunchArguments(text, for: item) }
    }
}
