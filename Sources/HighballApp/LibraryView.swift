import SwiftUI
import HighballKit

/// SwiftUI re-exports DeveloperToolsSupport.LibraryItem; this pins the name to ours
/// for the whole app target.
typealias LibraryItem = HighballKit.LibraryItem

/// Home is a launcher; Library browses the full collection.
struct LibraryView: View {
    @Environment(AppState.self) private var state
    @Environment(\.openSettings) private var openSettings
    let isHome: Bool
    @State private var search = ""
    @State private var selectedGame: LibraryItem?
    @State private var selectedLauncherID: String?
    /// The chips stay as they were left: they reset on every start, which a player reported as a
    /// bug (Discord, 2026-10-05, 0.10.8).
    @AppStorage("library.sourceFilter") private var sourceFilter: LibrarySource?
    @AppStorage("library.installedOnly") private var installedOnly = false
    @AppStorage("library.verifiedOnly") private var verifiedOnly = false
    /// Steam games of one account only, under the Steam filter: "" all, else a 64-bit Steam ID
    /// (AppState.steamOwners).
    @AppStorage("library.steamAccount") private var steamAccount = ""
    @AppStorage("library.macOnly") private var macOnly = false
    /// Shows the games the player hid, and only them, so one can be brought back (highball#445).
    /// Not kept across starts: a library that opened on its hidden games alone would look emptied.
    @State private var showingHidden = false
    #if DEBUG
    /// HB_DEBUG_GAME="<title>": the first library item whose title contains it opens a few seconds after
    /// launch, so a script can capture game pages without a click (highball#279's page was checked this
    /// way). Compiled out of releases.
    @State private var debugGame: LibraryItem?
    #endif

    /// The library without the games the player hid, or with the Hidden filter on, those alone.
    private var shown: [LibraryItem] {
        LibraryIndex.visible(state.libraryItems, hidden: state.hiddenItems, showingHidden: showingHidden)
    }

    private var filtered: [LibraryItem] {
        if isHome {
            return LibraryIndex.installedForHome(shown, title: state.displayTitle).filter(matchesSearch)
        }
        let account = activeSteamAccount   // once, not per item
        return shown.filter { item in
            if let sourceFilter, item.source != sourceFilter { return false }
            if installedOnly && !item.installedAnywhere { return false }
            // A game with no sign of whose it is is every account's (`.unknown`), so it stays, as
            // does one Highball cannot place (Steam for Mac's, or before the accounts are read).
            if let account, let owners = state.steamOwners(for: item), !owners.accounts.contains(account) { return false }
            // A native Mac version from any store: Steam's (MacSteamBuild), or one GOG or Epic lists.
            if macOnly && state.macSteamBuild(for: item) == nil && !state.macListed(item) && !item.installedOnMac { return false }
            if verifiedOnly {
                guard state.gameDB.entry(for: item)?.status == "verified-local" else { return false }
            }
            return matchesSearch(item)
        }
    }

    private func matchesSearch(_ item: LibraryItem) -> Bool {
        search.isEmpty || item.title.localizedCaseInsensitiveContains(search)
            || state.displayTitle(item).localizedCaseInsensitiveContains(search)
    }

    var body: some View {
        let results = filtered
        GeometryReader { geometry in
            let inset: CGFloat = 28
            let gridSpacing: CGFloat = 16
            let launcherWidth: CGFloat = 104
            let columnCount = max(1, Int((geometry.size.width - 2 * inset + gridSpacing) / (launcherWidth + gridSpacing)))
            let columns = isHome
                ? Array(repeating: GridItem(.flexible(minimum: launcherWidth, maximum: 160), spacing: gridSpacing), count: columnCount)
                : [GridItem(.adaptive(minimum: 140, maximum: 190), spacing: gridSpacing)]
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if isHome && search.isEmpty {
                            FeaturedGamesView(games: shown)
                        }
                        if results.isEmpty {
                            emptyState
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                ForEach(results) { item in
                                    LibraryTile(item: item, entry: entry(for: item), isLauncher: isHome,
                                                isSelected: selectedLauncherID == item.id,
                                                select: { selectLauncher(item.id) },
                                                openDetails: { selectLauncher(nil); selectedGame = item })
                                        .frame(maxWidth: .infinity)
                                        .id(item.id)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, inset).padding(.top, 18).padding(.bottom, 40)
                    .frame(maxWidth: .infinity, minHeight: isHome ? geometry.size.height : nil, alignment: .topLeading)
                    .background {
                        if isHome {
                            HomeKeyboard(
                                isEnabled: selectedLauncherID != nil,
                                move: { direction in
                                    moveLauncher(direction, results: results, columns: columnCount, scroll: scroll)
                                },
                                activate: { activateSelectedLauncher(in: results) },
                                cancel: { selectLauncher(nil) })
                                .frame(width: 0, height: 0)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
        }
        .onChange(of: results.map(\.id)) { _, ids in
            if let selectedLauncherID, !ids.contains(selectedLauncherID) { selectLauncher(nil) }
        }
        .onDisappear { if isHome { selectLauncher(nil) } }
        .navigationTitle(isHome ? L("Home") : L("Library"))
        .searchable(text: $search, prompt: L("Search your games"))
        .toolbar {
            if !isHome {
                ToolbarItem(placement: .automatic) { filterMenu }
            }
        }
        .navigationDestination(for: LibraryItem.self) { GameDetailView(passedItem: $0) }
        .navigationDestination(item: $selectedGame) { GameDetailView(passedItem: $0) }
        #if DEBUG
        .navigationDestination(item: $debugGame) { GameDetailView(passedItem: $0) }
        .task {
            guard let wanted = ProcessInfo.processInfo.environment["HB_DEBUG_GAME"] else { return }
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(1))
                if let item = state.libraryItems.first(where: { $0.title.localizedCaseInsensitiveContains(wanted) }) { debugGame = item; return }
            }
        }
        #endif
    }

    private func selectLauncher(_ id: String?) {
        selectedLauncherID = id
    }

    /// Arrow keys move the selection, and Return or Space opens it. HomeKeyboard listens to the
    /// window's key events, so focus never has to hop between tiles for navigation to keep working.
    private func moveLauncher(_ direction: MoveCommandDirection, results: [LibraryItem], columns: Int, scroll: ScrollViewProxy) {
        guard let selectedLauncherID,
              let index = results.firstIndex(where: { $0.id == selectedLauncherID }) else { return }
        let target = launcherDestination(from: index, direction: direction, columns: columns, count: results.count)
        guard target != index else { return }
        let id = results[target].id
        selectLauncher(id)
        scroll.scrollTo(id)
    }

    private func launcherDestination(from index: Int, direction: MoveCommandDirection, columns: Int, count: Int) -> Int {
        switch direction {
        case .left where index % columns > 0: return index - 1
        case .right where index % columns < columns - 1 && index + 1 < count: return index + 1
        case .up where index >= columns: return index - columns
        case .down where index / columns < (count - 1) / columns: return min(index + columns, count - 1)
        default: return index
        }
    }

    private func activateSelectedLauncher(in results: [LibraryItem]) {
        guard let selectedLauncherID,
              let item = results.first(where: { $0.id == selectedLauncherID }) else { return }
        let blocked = state.gameDB.entry(for: item)?.isBlocked == true
        let playable = (state.prefersMacBuild(item) || (item.installed && !blocked)) && !state.busy
        if playable && !state.isRunningNow(item) {
            state.play(item)
        } else {
            selectLauncher(nil)
            selectedGame = item
        }
    }

    private func entry(for item: LibraryItem) -> GameDBEntry? {
        state.gameDB.entry(for: item)
    }

    private var filterMenu: some View {
        let active = sourceFilter != nil || installedOnly || verifiedOnly || macOnly || showingHidden
        return Menu {
            Picker(L("Source"), selection: $sourceFilter) {
                Text(L("All")).tag(nil as LibrarySource?)
                Text("Steam").tag(Optional(LibrarySource.steam))
                Text("Epic").tag(Optional(LibrarySource.epic))
                Text("GOG").tag(Optional(LibrarySource.gog))
                if sourceFilter == .battlenet || state.libraryItems.contains(where: { $0.source == .battlenet }) {
                    Text("Battle.net").tag(Optional(LibrarySource.battlenet))
                }
                Text(L("Programs")).tag(Optional(LibrarySource.pin))
            }
            .pickerStyle(.inline)
            if sourceFilter == .steam, state.steamAccounts.count > 1 {
                Divider()
                Picker(L("All Steam accounts"), selection: $steamAccount) {
                    Text(L("All Steam accounts")).tag("")
                    ForEach(state.steamAccounts, id: \.id) { account in
                        Text(account.displayName).tag(String(account.id))
                    }
                }
            }
            Divider()
            Toggle(L("Installed"), isOn: $installedOnly)
            Toggle(L("Verified"), isOn: $verifiedOnly)
            Toggle("Mac", isOn: $macOnly)
            if showingHidden || state.libraryItems.contains(where: state.isHidden) {
                Toggle(L("Hidden"), isOn: $showingHidden)
            }
        } label: {
            Label(L("Filters"), systemImage: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
    }

    @ViewBuilder private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !search.isEmpty {
                ContentUnavailableView.search(text: search)
            } else if state.libraryItems.isEmpty && state.libraryLoading {
                ProgressView(L("Finding your games…"))
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .foregroundStyle(.secondary)
            } else if state.bottles.isEmpty {
                if state.busy {
                    Text(L("Highball is preparing your Windows environment. Your games will appear here."))
                        .foregroundStyle(.secondary)
                } else if !state.damagedBottles.isEmpty {
                    // A present-but-unreadable environment must never look like a brand-new install:
                    // the games are likely still on disk, so point at recovery, not "prepare one".
                    Text(state.damagedBottles.count == 1
                         ? L("An environment needs attention — Highball can't read its settings, so its games aren't showing.")
                         : L("Some environments need attention — Highball can't read their settings, so their games aren't showing."))
                        .foregroundStyle(.secondary)
                    Button(L("Open Troubleshooting")) { state.settingsTab = .troubleshooting; openSettings() }
                        .buttonStyle(.borderedProminent).tint(HB.amber)
                } else {
                    // An engine without an environment: an older install, or a stopped first run.
                    Text(L("One more step: Highball prepares a Windows environment for your games."))
                        .foregroundStyle(.secondary)
                    Button(L("Prepare it now")) { state.makeDefaultEnvironment() }
                        .buttonStyle(.borderedProminent).tint(HB.amber)
                }
            } else if state.libraryItems.isEmpty {
                whereAreYourGames
            } else if isHome {
                ContentUnavailableView(L("No installed games"), systemImage: "square.grid.2x2")
            } else if let source = sourceFilter, unconnected(source) {
                // A store's tab with nothing from that store and no account connected: the way in,
                // where "Nothing matches" said nothing about it (highball#604).
                HStack {
                    Spacer()
                    switch source {
                    case .steam: steamCard
                    case .epic: epicCard
                    default: gogCard
                    }
                    Spacer()
                }
                .padding(.top, 40)
            } else {
                Text(L("Nothing matches these filters.")).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 24)
    }

    /// Where your games are is a question anyone can answer (UX plan §3.2); Steam is not
    /// installed unasked, and a GOG or standalone user never waits for its first boot.
    private var whereAreYourGames: some View {
        VStack(alignment: .center, spacing: 22) {
            Text(L("Where are your games?")).font(.title.weight(.semibold))
            // Four cards in a row where there is room; fewer columns beside a wide sidebar.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) { sourceCards }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 250), spacing: 14)], spacing: 14) { sourceCards }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }

    /// A store with no game of its own in the library and no account behind it: Epic or GOG not
    /// connected, Steam not installed in the default environment.
    private func unconnected(_ source: LibrarySource) -> Bool {
        guard !state.libraryItems.contains(where: { $0.source == source }) else { return false }
        switch source {
        case .steam: return state.defaultBottle.map(state.steamInstalled) != true
        case .epic: return !state.epicSignedIn
        case .gog: return !state.gogSignedIn
        default: return false
        }
    }

    private var steamCard: some View {
        sourceCard(symbol: "gamecontroller.fill", title: L("Steam"),
                   button: state.defaultBottle.map(state.steamInstalled) == true ? L("Open Steam") : L("Install Steam")) { state.installSteam() }
    }

    private var epicCard: some View {
        sourceCard(symbol: "bag.fill", title: L("Epic Games"),
                   button: L("Connect Epic")) { state.showEpicSignIn = true }
    }

    private var gogCard: some View {
        sourceCard(symbol: "g.circle.fill", title: "GOG",
                   button: L("Connect GOG")) { state.showGOGSignIn = true }
    }

    @ViewBuilder private var sourceCards: some View {
        steamCard
        epicCard
        gogCard
        sourceCard(symbol: "folder.fill", title: L("A Windows program I have"),
                   button: L("Choose a file…")) { state.chooseProgramToRun() }
    }

    private func sourceCard(symbol: String, title: String, button: String, action: @escaping () -> Void) -> some View {
        GroupBox {
            Button(button, action: action)
                .disabled(state.busy)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        } label: {
            Label(title, systemImage: symbol)
        }
        .frame(idealWidth: 250, maxWidth: 250)
    }
}

extension LibraryView {
    /// The account filter in force: only under the Steam filter, so other stores' games never mix
    /// in; nil when it is off, or when what was picked no longer applies (one account left, or the
    /// picked one gone), so a stale choice never empties the library.
    private var activeSteamAccount: UInt64? {
        guard sourceFilter == .steam, state.steamAccounts.count > 1, let id = UInt64(steamAccount) else { return nil }
        return state.steamAccountName(id) != nil ? id : nil
    }
}

struct FilterChip: View {
    let label: String
    var symbol: String? = nil
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .semibold)) }
                Text(label)
            }
                .font(.system(size: 12.5, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(Capsule().fill(on ? HB.amber : HB.card))
                .overlay(Capsule().stroke(on ? HB.amber : HB.cardStroke))
                .foregroundStyle(on ? Color(red: 0.13, green: 0.08, blue: 0.01) : .secondary)
        }
        .buttonStyle(.plain)
    }
}

/// The launcher and cover grid share game actions and install status.
struct LibraryTile: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    let entry: GameDBEntry?
    let isLauncher: Bool
    let isSelected: Bool
    let select: () -> Void
    let openDetails: () -> Void
    @State private var coverDropTargeted = false

    private var blocked: Bool { entry?.isBlocked == true }
    /// Anti-cheat blocks the Windows build only: a native Mac one plays.
    private var playable: Bool { (state.prefersMacBuild(item) || (item.installed && !blocked)) && !state.busy }

    private var title: String { state.displayTitle(item) }

    private var launcherLabel: some View {
        VStack(spacing: 7) {
            GameIcon(game: item, size: 64)
                .padding(4)
                .background {
                    if isSelected { RoundedRectangle(cornerRadius: 18).fill(Color.accentColor.opacity(0.28)) }
                }
            Text(title).font(.callout).lineLimit(1)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background {
                    if isSelected { Capsule().fill(Color.accentColor.opacity(0.28)) }
                }
        }
        .contentShape(Rectangle())
    }

    private var coverLink: some View {
        NavigationLink(value: item) {
            VStack(alignment: .leading, spacing: 5) {
                let custom = state.coverStore.coverURL(for: item.id)
                GameArtwork(urls: [item.artworkTall, item.artworkWide], fallback: "gamecontroller",
                            localOverride: custom, coverVersion: state.coverVersion)
                    .aspectRatio(2 / 3, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay {
                        if coverDropTargeted {
                            RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2)
                        }
                    }
                    .onDrop(of: [.image], isTargeted: $coverDropTargeted) { state.acceptCoverDrop($0, for: item) }
                Text(title).font(.headline).lineLimit(1)
                HStack(spacing: 4) {
                    if item.installedOnMac || state.macSteamBuild(for: item) != nil || state.macListed(item) {
                        Image(systemName: "apple.logo")
                    }
                    Text(item.source.displayName)
                    if !item.installedAnywhere {
                        Image(systemName: item.source == .pin ? "exclamationmark.triangle" : "arrow.down.circle")
                    }
                    if isRunning {
                        Text(L("Running"))
                    } else if let verdict {
                        Text(verdict.0).foregroundStyle(verdict.1)
                    }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    var body: some View {
        Group {
            if isLauncher {
                Button(action: clickLauncher) { launcherLabel }
                    // The Home grid owns focus and the arrow keys; a tile click only selects.
                    .focusable(false)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityAction { activateLauncher() }
            } else {
                coverLink
            }
        }
        .buttonStyle(.plain)
        .help(title)
        // The rename field, on the tile being renamed only. A blank name is a reset.
        .alert(L("Rename"), isPresented: Binding(get: { state.renaming?.id == item.id },
                                                  set: { if !$0 { state.renaming = nil } })) {
            TextField(L("Name"), text: Binding(get: { state.renameText }, set: { state.renameText = $0 }))
            Button(L("Rename")) { state.rename(item, to: state.renameText) }
            Button(L("Cancel"), role: .cancel) { state.renaming = nil }
        } message: {
            Text(String(format: L("The store keeps calling it %@. Leave the field empty to go back to that name."), item.title))
        }
        .contextMenu {
            if isLauncher { Button(L("View game"), action: openDetails) }
            if let appid = item.steamAppID, let running = state.session(forAppID: appid) {
                Button(L("Stop")) { state.stopSession(running) }
            } else if playable { Button(L("Play")) { state.play(item) } }
            if MacAppStub.existing(for: item.title) != nil {
                Button(L("Remove the Mac app")) { state.removeMacApp(title: item.title) }
            } else if playable, item.installed, PlayLink.target(for: item) != nil {
                Button(L("Make a Mac app…")) { state.makeMacApp(for: item) }
            }
            Button(L("Choose cover image…")) { state.chooseCover(for: item) }
            if state.coverStore.coverURL(for: item.id) != nil {
                Button(L("Reset cover")) { state.resetCover(for: item) }
            }
            Button(L("Rename…")) { state.beginRename(item) }
            if NameStore.name(for: item.id, in: state.customNames) != nil {
                Button(L("Reset name")) { state.resetName(for: item) }
            }
            // Out of the library without touching the game (highball#445); the Hidden filter
            // lists it again.
            if state.isHidden(item) {
                Button(L("Show in library")) { state.setHidden(false, for: item) }
            } else {
                Button(L("Hide from library")) { state.setHidden(true, for: item) }
            }
            // Where the files are, without opening the game's page: one entry per installed build.
            if item.installed, let folder = state.programFolder(for: item) {
                Button(item.installedOnMac ? L("Show the Windows version in Finder") : L("Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }
            }
            if let mac = state.macFolder(for: item) {
                Button(item.installed ? L("Show the Mac version in Finder") : L("Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([mac])
                }
            }
            // A program someone added by hand leaves the library from its tile, not only from
            // the environment's programs list (highball-db#68). Steam and Epic entries follow
            // their stores' libraries, so they have no such button.
            if item.source == .pin, let bottleName = item.bottleName,
               let bottle = state.bottles.first(where: { $0.name == bottleName }),
               let pin = bottle.settings.pins.first(where: { $0.id == item.pinID }) {
                Divider()
                Button(L("Remove from list"), role: .destructive) { state.removePin(pin, from: bottle) }
            }
            // Removing the game itself, not just the entry: asked for on r/macgaming because
            // there was nowhere to do it (highball#185).
            if item.installed || ((item.source == .gog || item.source == .epic) && item.installedOnMac) { Divider() }
            if item.installed {
                Button(item.installedOnMac ? L("Uninstall the Windows version…") : L("Uninstall…"), role: .destructive) { state.askUninstall(item) }
                    .disabled(state.uninstallWaitsFor(item) != nil)
            }
            // A GOG Mac build is an app in the Mac games folder: to the Trash, where it can be put back,
            // once the player has seen what goes.
            if item.source == .gog, item.installedOnMac {
                Button(L("Move the Mac version to the Trash…"), role: .destructive) { state.pendingGOGMacTrash = item }
                    .disabled(state.busy || state.isRunningNow(item))
            }
            // Epic's goes through legendary, so its library stays right.
            if item.source == .epic, item.installedOnMac {
                Button(L("Remove the Mac version…"), role: .destructive) { state.pendingEpicMacUninstall = item }
                    .disabled(state.busy || state.isRunningNow(item))
            }
        }
    }

    private func clickLauncher() {
        if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown {
            if event.clickCount == 2 {
                activateLauncher()
            } else {
                select()
            }
        } else {
            activateLauncher()
        }
    }

    private func activateLauncher() {
        select()
        if playable && !isRunning { state.play(item) } else { openDetails() }
    }

    private var verdict: (String, Color)? { verdictLabel(entry?.status) }
    private var isRunning: Bool { state.isRunningNow(item) }
}

/// Shared verdict mapping (was embedded in GameCard).
func verdictLabel(_ status: String?) -> (String, Color)? {
    switch status {
    case "verified-local": return (L("Verified"), HB.good)
    case "reported-upstream": return (L("Reported"), .secondary)
    case "community": return (L("Community"), HB.warn)
    case let s? where s.hasPrefix("blocked-"): return (L("Blocked"), HB.bad)
    default: return nil
    }
}

extension LibrarySource {
    var displayName: String {
        switch self {
        case .steam: "Steam"
        case .epic: "Epic"
        case .gog: "GOG"
        case .pin: L("Windows program")
        case .battlenet: "Battle.net"
        }
    }
}
