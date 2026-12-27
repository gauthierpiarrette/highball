import SwiftUI
import HighballKit

/// SwiftUI re-exports DeveloperToolsSupport.LibraryItem; this pins the name to ours
/// for the whole app target.
typealias LibraryItem = HighballKit.LibraryItem

extension LibrarySource {
    /// Use the same name on the game page and in VoiceOver, never the stored "pin" identifier.
    var displayName: String {
        switch self {
        case .steam: "Steam"
        case .epic: "Epic Games"
        case .gog: "GOG"
        case .battlenet: "Battle.net"
        case .pin: L("Windows program")
        }
    }
}

// One Library (Phase 2): the app's primary surface. One uniform cover grid across all
// bottles and sources — store is a corner badge and a filter chip, never a section; the
// bottle is a per-game property on the detail page, never the navigation.

struct LibraryView: View {
    @Environment(AppState.self) private var state
    @Environment(\.openSettings) private var openSettings
    @State private var search = ""
    /// The chips stay as they were left: they reset on every start, which a player reported as a
    /// bug (Discord, 2026-10-05, 0.10.8).
    @AppStorage("library.sourceFilter") private var sourceFilter: LibrarySource?
    /// Off by default since the Home row (highball#252): installed games lead the screen in their
    /// own row, so the owned library below them is what the grid is for. On, it keeps every store
    /// to its installed games alike; it used to let Epic's owned games through until touched, and
    /// that read as a bug (highball#257).
    @AppStorage("library.installedOnly") private var installedOnly = false
    @AppStorage("library.verifiedOnly") private var verifiedOnly = false
    /// Steam games of one account only, under the Steam filter: "" all, else a 64-bit Steam ID
    /// (AppState.steamOwners).
    @AppStorage("library.steamAccount") private var steamAccount = ""
    @AppStorage("library.macOnly") private var macOnly = false
    /// The cover grid or the list of the same games (LibraryListView). The grid stays the default.
    @AppStorage("library.layout") private var layout: LibraryLayout = .grid
    /// The list's sort and columns. They live here, not in the list, so the sorted order can be kept
    /// across layout switches (listCache) and redrawn without sorting again.
    @AppStorage("library.listSortColumn") private var listSort: LibraryColumn = .title
    @AppStorage("library.listSortAscending") private var listAscending = true
    @AppStorage("library.listHiddenColumns") private var listHidden = LibraryColumn.hiddenDefaultText
    @AppStorage("library.listColumnOrder") private var listOrder = ""
    @State private var listCache: LibraryListCache?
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
            if !search.isEmpty && !item.title.localizedCaseInsensitiveContains(search)
                && !state.displayTitle(item).localizedCaseInsensitiveContains(search) { return false }
            return true
        }
    }

    /// The Home row: installed games, the most recently played first (highball#252, the first
    /// piece taken from PR #230). Only once the grid holds more than the row, with a handful of
    /// games and nothing owned besides them the row would repeat every tile.
    private var homeItems: [LibraryItem] {
        let installed = LibraryIndex.installedForHome(shown)
        guard shown.count > 6, shown.count > installed.count else { return [] }
        return installed
    }

    var body: some View {
        // The list's sorted order: the cached one while its input is unchanged, so a layout switch or a
        // re-render costs no sort. Only the list needs it.
        let listSortInForce = LibraryColumn.effectiveSort(listSort, ascending: listAscending, hidden: LibraryColumn.hidden(in: listHidden))
        // Read here, so the list redraws when Steam for Mac's games change (LibrarySizes).
        let listSizes = LibrarySizes(state: state)
        let listInput = layout == .list ? LibrarySortInput.make(filtered, column: listSortInForce.column, ascending: listSortInForce.ascending, sizes: listSizes, state: state) : nil
        let listItems = listInput.map(cachedListItems) ?? []
        return Group {
            if layout == .list && !filtered.isEmpty {
                listPage(listItems, sizes: listSizes)
            } else {
                gridPage
            }
        }
        .background(BottleBackdrop())
        .searchable(text: $search, prompt: L("Search your games"))
        .navigationDestination(for: LibraryItem.self) { GameDetailView(passedItem: $0) }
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
        // One presenter for the rename prompt: one alert per tile or row would be 1,200 presenters.
        .alert(L("Rename"), isPresented: Binding(get: { state.renaming != nil },
                                                  set: { if !$0 { state.renaming = nil } })) {
            TextField(L("Name"), text: Binding(get: { state.renameText }, set: { state.renameText = $0 }))
            Button(L("Rename")) {
                if let item = state.renaming { state.rename(item, to: state.renameText) }
            }
            Button(L("Cancel"), role: .cancel) { state.renaming = nil }
        } message: {
            if let item = state.renaming {
                Text(String(format: L("The store keeps calling it %@. Leave the field empty to go back to that name."), item.title))
            }
        }
        // A stored sort on a column that is hidden goes back to Title, ascending, now, so showing that column
        // later cannot revive it. The same happens on every hide (LibraryListView.hide).
        .onChange(of: listHidden, initial: true) { _, hidden in
            if LibraryColumn.hidden(in: hidden).contains(listSort) { listSort = .title; listAscending = true }
        }
        .onChange(of: listInput, initial: true) { _, value in
            // A hit on the cached input writes nothing, so a switch back to the list costs no extra pass.
            if let value, listCache?.input != value { listCache = LibraryListCache(input: value, items: listItems) }
        }
    }

    /// The cover grid, with the Home row above it.
    private var gridPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                filterBar
                // Installed games first, large, with Play on the cover. The verdict stays under
                // every cover, the grid below keeps every game, and the row steps aside as soon as
                // a search or a filter is on.
                if !homeItems.isEmpty && search.isEmpty && sourceFilter == nil && !installedOnly && !verifiedOnly && !macOnly && !showingHidden {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            HB.eyebrow(L("Installed games"))
                            Text("\(homeItems.count)").font(.caption.monospaced()).foregroundStyle(.tertiary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 16) {
                                ForEach(homeItems) { item in
                                    LibraryTile(item: item, entry: entry(for: item), width: 176, playOnCover: true)
                                }
                            }
                            // Room inside the clip for a hovered tile's scale, stroke and shadow,
                            // which the scroll view cut off at the top (2026-09-26). The negative
                            // padding outside keeps the row where it was.
                            .padding(.vertical, 14).padding(.horizontal, 10)
                        }
                        .padding(.vertical, -14).padding(.horizontal, -10)
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        HB.eyebrow(L("Library"))
                        Text("\(filtered.count)").font(.caption.monospaced()).foregroundStyle(.tertiary)
                        Spacer()
                        layoutPicker
                    }
                    if filtered.isEmpty {
                        emptyState
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 190), spacing: 14)],
                                  spacing: 18) {
                            ForEach(filtered) { item in
                                LibraryTile(item: item, entry: entry(for: item))
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 28).padding(.top, 18).padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The list is its own bounded scroll view, under the filter bar and the count. The Home row is the
    /// grid's section, so the list does not show it.
    private func listPage(_ items: [LibraryItem], sizes: LibrarySizes) -> some View {
        VStack(alignment: .leading, spacing: 26) {
            filterBar
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    HB.eyebrow(L("Library"))
                    Text("\(items.count)").font(.caption.monospaced()).foregroundStyle(.tertiary)
                    Spacer()
                    LibraryListControls(sortColumn: $listSort, sortAscending: $listAscending,
                                        columnOrder: $listOrder, hiddenColumns: $listHidden)
                    layoutPicker
                }
                LibraryListView(items: items, sizes: sizes, sortColumn: $listSort, sortAscending: $listAscending,
                                columnOrder: $listOrder, hiddenColumns: $listHidden)
                    .frame(maxHeight: .infinity)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 28).padding(.top, 18).padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The list's order for an input: the cached one while the input is unchanged, else sorted now.
    private func cachedListItems(_ input: LibrarySortInput) -> [LibraryItem] {
        if let listCache, listCache.input == input { return listCache.items }
        return LibrarySortInput.items(input)
    }

    /// Grid or list over the same games. It sits on the heading row, not the filter bar, so the chips keep
    /// their width at the window's minimum.
    private var layoutPicker: some View {
        Picker(L("Layout"), selection: $layout) {
            Image(systemName: "square.grid.2x2").accessibilityLabel(L("Cover grid")).tag(LibraryLayout.grid)
            Image(systemName: "list.bullet").accessibilityLabel(L("List")).tag(LibraryLayout.list)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }

    private func entry(for item: LibraryItem) -> GameDBEntry? {
        state.gameDB.entry(for: item)
    }

    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                sourceFilters
                Divider().frame(height: 16)
                statusFilters
                Spacer()
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { sourceFilters }
                HStack(spacing: 8) { statusFilters }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sourceFilters: some View {
        Group {
            FilterChip(label: L("All"), on: sourceFilter == nil) { sourceFilter = nil }
            FilterChip(label: "Steam", on: sourceFilter == .steam) { sourceFilter = .steam }
            // Steam's own sub-filter, with more than one Steam account on this Mac: whose games.
            if sourceFilter == .steam, state.steamAccounts.count > 1 { steamAccountMenu }
            FilterChip(label: "Epic", on: sourceFilter == .epic) { sourceFilter = .epic }
            FilterChip(label: "GOG", on: sourceFilter == .gog) { sourceFilter = .gog }
            // Only once Battle.net has installed something: most libraries never have a game from it.
            if sourceFilter == .battlenet || state.libraryItems.contains(where: { $0.source == .battlenet }) {
                FilterChip(label: "Battle.net", on: sourceFilter == .battlenet) { sourceFilter = .battlenet }
            }
            FilterChip(label: L("Programs"), on: sourceFilter == .pin) { sourceFilter = .pin }
        }
    }

    private var statusFilters: some View {
        Group {
            FilterChip(label: L("Installed"), on: installedOnly) { installedOnly.toggle() }
            FilterChip(label: L("Verified"), on: verifiedOnly) { verifiedOnly.toggle() }
            FilterChip(label: "Mac", symbol: "apple.logo", on: macOnly) { macOnly.toggle() }
                .help(L("Games with a native Mac version, which runs without Wine."))
            // Only once a game in the library is hidden: the chip is the way back to it.
            if showingHidden || state.libraryItems.contains(where: state.isHidden) {
                FilterChip(label: L("Hidden"), on: showingHidden) { showingHidden.toggle() }
                    .help(L("Shows the games you hid. Show in library on a game's menu brings it back."))
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.libraryItems.isEmpty && state.libraryLoading {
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
            VStack(spacing: 6) {
                Text(L("Where are your games?")).font(.title.weight(.semibold))
                Text(L("Pick one to start. You can add the others any time.")).foregroundStyle(.secondary)
            }
            // Four cards in a row where the window is wide enough, two by two where it isn't.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) { sourceCards }
                LazyVGrid(columns: [GridItem(.fixed(250), spacing: 14), GridItem(.fixed(250), spacing: 14)], spacing: 14) { sourceCards }
            }
            Text(L("Battle.net, the EA app, Ubisoft Connect and Rockstar are under Add games."))
                .font(.caption).foregroundStyle(.tertiary)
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
        sourceCard(symbol: "gamecontroller.fill", accent: true, title: L("Steam"),
                   text: L("Install Steam and sign in. Your Steam library shows up here. Its first start takes 15 to 25 minutes."),
                   button: state.defaultBottle.map(state.steamInstalled) == true ? L("Open Steam") : L("Install Steam")) { state.installSteam() }
    }

    private var epicCard: some View {
        sourceCard(symbol: "bag.fill", accent: false, title: L("Epic Games"),
                   text: L("Connect your Epic account. Your games install straight into Highball."),
                   button: L("Connect Epic")) { state.showEpicSignIn = true }
    }

    private var gogCard: some View {
        sourceCard(symbol: "g.circle.fill", accent: false, title: "GOG",
                   text: L("Connect your GOG account. Your games install straight into Highball."),
                   button: L("Connect GOG")) { state.showGOGSignIn = true }
    }

    @ViewBuilder private var sourceCards: some View {
        steamCard
        epicCard
        gogCard
        sourceCard(symbol: "folder.fill", accent: false, title: L("A Windows program I have"),
                   text: L("An installer or game from your Mac. Or drop it onto this window."),
                   button: L("Choose a file…")) { state.chooseProgramToRun() }
    }

    private func sourceCard(symbol: String, accent: Bool, title: String, text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: symbol).font(.title3)
                .frame(width: 42, height: 42)
                .background(Circle().fill(accent ? HB.amber : Color.white.opacity(0.08)))
                .foregroundStyle(accent ? Color.black : Color.secondary)
            Text(title).font(.headline)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if accent {
                Button(button, action: action).buttonStyle(.borderedProminent).tint(HB.amber).disabled(state.busy)
            } else {
                Button(button, action: action).buttonStyle(.bordered).disabled(state.busy)
            }
        }
        .padding(18)
        .frame(width: 250, height: 230, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(HB.card))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent ? HB.amber.opacity(0.5) : HB.cardStroke))
    }
}

extension LibraryView {
    /// The account filter in force: only under the Steam filter, so other stores' games never mix
    /// in; nil when it is off, or when what was picked no longer applies (one account left, or the
    /// picked one gone), so a stale choice never empties the library.
    var activeSteamAccount: UInt64? {
        guard sourceFilter == .steam, state.steamAccounts.count > 1, let id = UInt64(steamAccount) else { return nil }
        return state.steamAccountName(id) != nil ? id : nil
    }

    private var steamAccountLabel: String {
        activeSteamAccount.flatMap { state.steamAccountName($0) } ?? L("All Steam accounts")
    }

    var steamAccountMenu: some View {
        Menu {
            Button(L("All Steam accounts")) { steamAccount = "" }
            Divider()
            ForEach(state.steamAccounts, id: \.id) { account in
                Button(account.displayName) { steamAccount = String(account.id) }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "person.crop.circle").font(.system(size: 11, weight: .semibold))
                Text(steamAccountLabel)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .font(.system(size: 12.5, weight: .semibold))
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(Capsule().fill(activeSteamAccount == nil ? HB.card : HB.amber))
            .overlay(Capsule().stroke(activeSteamAccount == nil ? HB.cardStroke : HB.amber))
            .foregroundStyle(activeSteamAccount == nil ? .secondary : Color(red: 0.13, green: 0.08, blue: 0.01))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(L("Steam games of one account on this Mac: the one that installed them, or was signed in when they appeared. A game with no sign of whose it is shows under every account."))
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

/// The 2:3 portrait cover tile. Not GameCard: portrait geometry, title below the art,
/// click = detail, hover-play = launch.
struct LibraryTile: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    let entry: GameDBEntry?
    var width: CGFloat? = nil
    /// The Home row shows Play on the cover without a hover, as a visible control, where the
    /// grid keeps it for the hover so covers stay clean at a glance.
    var playOnCover = false
    @State private var hovering = false
    @State private var coverDropTargeted = false

    private var blocked: Bool { entry?.isBlocked == true }
    /// Anti-cheat blocks the Windows build only: a native Mac one plays.
    private var playable: Bool { (state.prefersMacBuild(item) || (item.readyOnWindows && !blocked)) && !state.busy }

    var body: some View {
        NavigationLink(value: item) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    CoverArt(item: item)
                        .saturation(blocked && !item.installedOnMac ? 0.15 : (item.installedAnywhere ? 1 : 0.45))
                        .brightness(item.installedAnywhere ? 0 : -0.08)
                    // The hover Play of the grid. A Home row tile keeps its corner Play instead: the
                    // button jumping from the corner to the middle under the pointer read as odd
                    // (Discord, 2026-10-05).
                    if hovering && playable && !playOnCover {
                        ZStack {
                            Color.black.opacity(0.25)
                            Button { hovering = false; state.play(item) } label: {
                                ZStack {
                                    Circle().fill(HB.amber).frame(width: 44, height: 44)
                                        .shadow(color: .black.opacity(0.45), radius: 9, y: 3)
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 17, weight: .bold))
                                        .foregroundStyle(Color(red: 0.13, green: 0.08, blue: 0.01))
                                        .offset(x: 1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        .transition(.opacity)
                    }
                    SourceBadge(source: item.source, mac: state.macSteamBuild(for: item), macListed: state.macListed(item),
                                macInstalled: (item.source == .gog || item.source == .epic) && item.installedOnMac)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(6)
                    if let appid = item.steamAppID, state.session(forAppID: appid) != nil {
                        Text(L("Running"))
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(HB.good.opacity(0.9), in: Capsule())
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                            .padding(6)
                    }
                    if item.needsSteamUpdate {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.white).padding(4)
                            .background(.black.opacity(0.75), in: Circle())
                            .help(L("Update required"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(6)
                    } else if !item.installedAnywhere {
                        // A program you added whose file is gone has nothing to download: say so
                        // instead (highball#269).
                        Group {
                            if item.source == .pin {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .help(L("This program's file isn't there. Plug in the drive it is on, or remove it from the environment's programs."))
                            } else {
                                Image(systemName: "arrow.down.circle.fill")
                            }
                        }
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(6)
                    }
                    // The visible Play of the Home row, bottom right, clear of the badge and of
                    // the Running pill. It stays there while the pointer is in.
                    if playOnCover && playable && !isRunning {
                        Button { state.play(item) } label: {
                            ZStack {
                                Circle().fill(HB.amber).frame(width: 34, height: 34)
                                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                                Image(systemName: "play.fill")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(Color(red: 0.13, green: 0.08, blue: 0.01))
                                    .offset(x: 1)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(format: L("Play %@"), state.displayTitle(item)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(8)
                    }
                }
                .aspectRatio(2 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .contentShape(RoundedRectangle(cornerRadius: 9))   // hits stop where the cover is drawn, see CoverArt
                // An image dropped on the tile becomes the cover, so nobody has to walk a file
                // browser for it (highball#175). Only images are claimed here, so a dropped
                // Windows program still reaches the window's own handler and runs.
                .onDrop(of: [.image], isTargeted: $coverDropTargeted) { providers in
                    state.acceptCoverDrop(providers, for: item)
                }
                .overlay(RoundedRectangle(cornerRadius: 9)
                    .stroke(coverDropTargeted ? HB.amber : (hovering ? HB.amber.opacity(0.55) : HB.cardStroke),
                            lineWidth: coverDropTargeted ? 2 : 1))
                .scaleEffect(hovering ? 1.02 : 1)
                .shadow(color: .black.opacity(hovering ? 0.4 : 0.2), radius: hovering ? 12 : 5, y: 3)

                Text(state.displayTitle(item))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                // Always reserve the verdict line: cells without one were shorter, and
                // LazyVGrid centers cells vertically, so those covers sank below the row.
                Text(verdict?.0 ?? " ")
                    .font(.system(size: 9, weight: .semibold).monospaced())
                    .foregroundStyle(verdict?.1 ?? .clear)
            }
            .frame(width: width)
        }
        .buttonStyle(.plain)
        .animation(.spring(duration: 0.2), value: hovering)
        // Continuous hover, not onHover: onHover only reports crossing the tile's edge, so a
        // game started from the play button took the screen with the pointer still inside, the
        // exit never came, and the play button stayed on that tile after coming back, while the
        // tile actually under the pointer stayed dark until it was left and re-entered
        // (highball#224). Leaving the app also clears it.
        .onContinuousHover { phase in
            switch phase {
            case .active: if !hovering { hovering = true }
            case .ended: hovering = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            hovering = false
        }
        .help(Self.tooltip(entry?.notes) ?? item.title)
        .contextMenu {
            LibraryItemMenu(item: item, playable: playable)
        }
        .accessibilityLabel("\(item.title), \(item.source.displayName)\(installationLabel)")
    }

    private var installationLabel: String {
        if item.installedOnMac { return ", " + (item.source == .steam ? L("Installed in Steam for Mac") : L("Mac version installed")) }
        if item.needsSteamUpdate { return ", " + L("Update required") }
        return item.installed ? "" : ", " + L("Not installed")
    }

    private var verdict: (String, Color)? { verdictLabel(entry?.status) }
    private var isRunning: Bool { item.steamAppID.map { state.session(forAppID: $0) != nil } ?? false }
}

/// The menu of a game in the library, shared by the grid's tile and the list's row.
struct LibraryItemMenu: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    /// Whether Play is offered: the tile's rule, so the menu and the Play button agree.
    let playable: Bool

    var body: some View {
        Group {
            if let appid = item.steamAppID, let running = state.session(forAppID: appid) {
                Button(L("Stop")) { state.stopSession(running) }
            } else if playable { Button(L("Play")) { state.play(item) } }
            if state.hasMacApp(libraryID: item.id) {
                Button(L("Remove the Mac app")) { state.removeMacApp(libraryID: item.id) }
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
}

/// Shared verdict mapping (was embedded in GameCard).
func verdictLabel(_ status: String?) -> (String, Color)? {
    switch status {
    case "verified-local": return (L("Verified"), HB.good)
    case "reported-upstream": return (L("Reported"), Color(red: 0.55, green: 0.70, blue: 0.90))
    case "community": return (L("Community"), HB.warn)
    case let s? where s.hasPrefix("blocked-"): return (L("Blocked"), HB.bad)
    default: return nil
    }
}

struct SourceBadge: View {
    let source: LibrarySource
    /// A native Mac build on Steam (MacSteamBuild): an Apple logo in front of the label, and the
    /// whole badge lit when Steam for Mac has it installed.
    var mac: MacSteamBuild? = nil
    /// GOG's or Epic's catalog lists a Mac version (LibraryItem.macListed): the logo, unlit.
    var macListed = false
    /// That Mac version is installed (a GOG Mac build): the badge lit, as for Steam for Mac.
    var macInstalled = false
    private var label: String {
        switch source { case .steam: "STEAM"; case .epic: "EPIC"; case .gog: "GOG"; case .pin: "EXE"; case .battlenet: "BATTLE.NET" }
    }
    private var lit: Bool { mac == .installed || macInstalled }
    var body: some View {
        HStack(spacing: 3) {
            if mac != nil || macListed || macInstalled { Image(systemName: "apple.logo").font(.system(size: 8, weight: .semibold)) }
            Text(label)
        }
            .font(.system(size: 8.5, weight: lit ? .bold : .medium).monospaced())
            .kerning(0.4)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(lit ? .white.opacity(0.92) : .black.opacity(0.55)))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.white.opacity(lit ? 0 : 0.18), lineWidth: 0.5))
            .foregroundStyle(lit ? .black : .white.opacity(0.92))
            .help(macInstalled ? L("Mac version installed") : lit ? L("Installed in Steam for Mac") : mac != nil ? L("Native Mac build on Steam")
                  : macListed ? (source == .gog ? L("GOG lists a Mac version") : L("Epic lists a Mac version")) : "")
    }
}

/// Portrait cover with a fallback chain: tall art → wide art scaled to fill → placeholder.
/// AsyncImage can't chain URLs itself, so the state walks the chain on failure. Steam's
/// library_600x900 404s for some older appids — the fallback is not optional polish.
struct CoverArt: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    /// The list's small cover: a downscaled bitmap decoded off the main thread and cached
    /// (CachedGalleryImageLoader.thumbnail), so a list of 1,200 games decodes no full-size art.
    var thumbnail = false
    @State private var stage = 0
    @State private var thumbnailImage: NSImage?
    /// The cover version whose chosen cover failed to decode (thumbnail mode), so the chain is shown instead.
    @State private var failedChosenVersion: Int?
    /// The index into thumbnailCandidates that failed last (thumbnail mode); past the end, the placeholder.
    @State private var thumbnailStage = 0

    /// The artwork links in the order to try them, without repeats: tall, then wide unless it is the same link.
    private var thumbnailCandidates: [URL] {
        var seen = Set<URL>()
        return [item.artworkTall, item.artworkWide].compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    private var url: URL? {
        switch stage {
        case 0: item.artworkTall ?? item.artworkWide
        case 1: item.artworkTall != nil ? item.artworkWide : nil
        default: nil
        }
    }

    var body: some View {
        // The tile takes the size its parent proposes; the image lives in an overlay, so its
        // own dimensions never take part in layout and the crop is a plain clip. The previous
        // GeometryReader-and-frame form rendered nothing on a macOS 27 beta for any image whose
        // aspect was not exactly 2:3 (#64): a chosen cover, or Steam's wide fallback art.
        Color.clear
            .overlay {
                // A user-chosen cover always wins (coverVersion invalidates after changes).
                if thumbnail {
                    thumbnailView
                } else if let custom = state.coverStore.coverURL(for: item.id),
                   let image = NSImage(contentsOf: custom) {
                    Image(nsImage: image).resizable().scaledToFill().id(state.coverVersion)
                } else if let url {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFill()
                        case .failure:
                            placeholder.onAppear { stage += 1 }
                        default:
                            Rectangle().fill(HB.card)
                        }
                    }
                } else {
                    placeholder
                }
            }
            .clipped()
            // clipped() trims the drawing, not hit testing: a wide cover scaled to fill (Steam's
            // fallback art, Half-Life 2's demo, Heartopia) still caught the pointer over the
            // neighbouring tiles, so the tile to the left showed the next one's play button and
            // its clicks went nowhere (seen on an M4, 2026-10-01). Hits stop at the visible cover.
            .contentShape(Rectangle())
    }

    /// The list's cover: the grid's order (a chosen cover, else the chain), loaded as a thumbnail. Its task runs
    /// only here, so a grid cover has none.
    @ViewBuilder private var thumbnailView: some View {
        // Read unconditionally: with no custom cover the version is otherwise never observed, and choosing the first one would not reload the row.
        let version = state.coverVersion
        // A chosen cover that fails to decode falls through to the chain, as the grid's NSImage(contentsOf:) does.
        let chosen = state.coverStore.coverURL(for: item.id)
        let useChosen = chosen != nil && failedChosenVersion != version
        let requested = useChosen ? chosen : thumbnailCandidates.dropFirst(thumbnailStage).first
        let loadVersion = useChosen ? version : 0
        Group {
            if let thumbnailImage {
                Image(nsImage: thumbnailImage).resizable().scaledToFill()
            } else if requested != nil {
                Rectangle().fill(HB.card)
            } else {
                placeholder
            }
        }
        .task(id: "\(thumbnailStage) \(thumbnailCandidates.map(\.absoluteString)) \(requested?.absoluteString ?? "") \(loadVersion)") {
            thumbnailImage = nil
            guard let requested else { return }
            let image = await CachedGalleryImageLoader.shared.thumbnail(at: requested, version: loadVersion)
            guard !Task.isCancelled else { return }
            thumbnailImage = image
            // A failed link moves on to the next one, as the grid's AsyncImage does; past the last, the placeholder stays.
            // Until the cover changes again, a failed chosen cover is skipped.
            if image == nil {
                if useChosen { failedChosenVersion = version } else { thumbnailStage += 1 }
            }
        }
        // New artwork links from a library refresh start the chain again from the first one.
        .onChange(of: thumbnailCandidates) { _, _ in thumbnailStage = 0 }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [HB.card, HB.ground], startPoint: .top, endPoint: .bottom)
            Text(String(item.title.prefix(1)))
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .foregroundStyle(.quaternary)
        }
    }
}

extension LibraryTile {
    /// A tooltip is a glance, not the whole entry: the first sentence of the notes, capped.
    static func tooltip(_ notes: String?) -> String? {
        guard let notes, !notes.isEmpty else { return nil }
        let first = notes.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? notes
        let sentence = first.trimmingCharacters(in: .whitespaces) + "."
        return sentence.count <= 160 ? sentence : String(sentence.prefix(157)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
