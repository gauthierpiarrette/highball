import SwiftUI
import HighballKit

/// Store media and game details alongside the Highball launch controls.
struct GameDetailView: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow
    let passedItem: LibraryItem
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storeDetails: SteamGameDetails?
    /// The registry's ActiveUser for the game's environment, as last read (accountNote).
    @State private var activeUserRead: ActiveUserRead?
    @State private var sizes: AppState.InstalledSizes?
    @State private var windowsEstimate: DownloadEstimate?
    @State private var macEstimate: DownloadEstimate?
    /// The estimates have been asked for and answered (or not): "Checking…" until then, "Unknown" after.
    @State private var estimatesDone = false
    /// How this GOG game's saves sync, per version; asked when the page opens.
    @State private var cloudSetup: GOGSaves.CloudSetup?
    @State private var cloudSetupAsked = false
    /// The installed Mac build's cloud-save locations Highball syncs: the ones resolveMac gives a
    /// folder, as the play sync does (gogMacSaveLocations). The others are left alone.
    @State private var macSyncedSaves: [GOGSaves.Location] = []
    @State private var showCloudHelp = false
    @State private var loadingDetails = true
    @State private var expandedDescription = false
    @State private var showLaunchDetails = false
    @State private var showWhy = false
    @State private var headerVisible = true
    @State private var iconDropTargeted = false
    /// The game keeps saves in Epic's cloud (EpicSaves.supportsCloudSaves): read once per page.
    @State private var epicCloudSaves = false
    /// Where legendary keeps the game's saves, once a sync has worked it out.
    @State private var epicSaveFolder: URL?
    /// When this install's saves last synced with GOG or Epic, for the Cloud saves setting.
    @State private var lastSynced: Date?
    /// The live row: after an install, a delete or a rename, the passed-in copy goes stale.
    /// The page's item as the library has it now. A program's id carries its environment's name, so
    /// after a move or a rename the page finds it by its own uuid (highball#753), or it showed the
    /// environment the program had left.
    private var item: LibraryItem {
        state.libraryItems.first { $0.id == passedItem.id }
            ?? LibraryIndex.pinItem(withSameProgramAs: passedItem, in: state.libraryItems)
            ?? passedItem
    }

    private var entry: GameDBEntry? {
        var row = state.gameDB.entry(for: item)
        // On a game's preview route the route's mode is the game's, whatever the row verified for its other route.
        if let recipe = fixRecipe, recipe.isPreviewRoute {
            row?.renderer = recipe.renderer; row?.rendererMinMacOS = nil
            if let verified = recipe.previewRouteVerified { row?.verified = verified; row?.lastVerified = recipe.lastVerified?.date }
        }
        return row
    }
    private var bottle: Bottle? { item.bottleName.flatMap { name in state.bottles.first { $0.name == name } } }
    private var blocked: Bool { entry?.isBlocked == true }
    /// Steam already has an appmanifest for it (downloading or updating), as opposed to a game
    /// that is only owned.
    private var steamHasManifest: Bool {
        guard let name = item.bottleName, let appid = item.steamAppID else { return false }
        return state.gamesByBottle[name]?.contains { $0.appid == appid } == true
    }
    private var fixRecipe: HighballKit.Recipe? { state.fixRecipe(for: item) }
    private var fixApplied: Bool {
        guard let fixRecipe, let bottle else { return false }
        return bottle.settings.recipes.contains(fixRecipe.id) && fixRecipe.artifactsPresent(driveC: bottle.driveC, steamGames: state.gamesByBottle[bottle.name] ?? [])
    }
    private var running: GameSession? {
        if let appid = item.steamAppID, let s = state.session(forAppID: appid) { return s }
        return state.runningSessions.first { $0.title == item.title && $0.bottleName == item.bottleName }
    }
    private var verdict: GamePageCopy.Verdict { GamePageCopy.verdict(entry, myChip: state.machineChip) }
    private var willDo: [GamePageCopy.WillDo] {
        GamePageCopy.willDo(entry, recipe: fixRecipe, applied: fixApplied, bottleRenderer: bottle?.settings.renderer ?? .dxvk,
                            explicit: (bottle?.settings.rendererExplicit ?? false) && fixRecipe?.isPreviewRoute != true, gameOverride: state.rendererOverride(for: item),
                            needsDirect3D12: item.installed && entry?.nativeVulkan != true && state.programNeedsDirect3D12(item))
    }
    private var storeAppID: Int? { item.steamAppID }

    private struct ActiveUserRead: Equatable {
        let bottle: String
        let user: UInt64?
    }

    /// What the ActiveUser task depends on: the Steam game's environment, whether its Steam runs,
    /// and whether more than one account uses it.
    private struct AccountWatch: Equatable {
        let bottle: String?
        let running: Bool
        let severalAccounts: Bool
    }

    private var accountWatch: AccountWatch {
        let name = item.source == .steam && item.steamAppID != nil ? item.bottleName : nil
        return AccountWatch(bottle: name, running: name.map { state.steamClients.contains($0) } ?? false,
                            severalAccounts: name.map { (state.steamAccountsByBottle[$0]?.count ?? 0) > 1 } ?? false)
    }

    /// Who installed this Steam game, and whether Steam is signed in, or signed in last, to an
    /// account that may not have it: "is signed in" only while that Steam runs, and an account
    /// the Account row counts as having the game is never warned about.
    private func accountNote(_ owners: SteamAccounts.Owners?) -> SteamAccounts.GameNote? {
        guard item.source == .steam, let name = item.bottleName, let read = activeUserRead, read.bottle == name else { return nil }
        return SteamAccounts.note(installedBy: state.steamInstaller(for: item),
                                  accounts: state.steamAccountsByBottle[name] ?? [], activeUser: read.user,
                                  steamRunning: state.steamClients.contains(name),
                                  owners: owners?.reason == .unknown ? nil : owners?.accounts)
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    let width = max(0, min(geometry.size.width - 64, 1320))
                    VStack(alignment: .leading, spacing: 16) {
                        productHeader
                        factsStrip
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        GameMediaGallery(item: item, details: storeDetails, width: width)
                        platforms
                    }
                    aboutGame(width: width)
                    compatibility
                    libraryInfo
                }
                .padding(32)
                .frame(maxWidth: 1384, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(state.displayTitle(item))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !headerVisible, running != nil || (item.installed && !blocked) || state.prefersMacBuild(item) {
                    Button(action: quickPlay) {
                        Label(running == nil ? L("Play") : L("Stop"), systemImage: running == nil ? "play.fill" : "stop.fill")
                    }
                    .disabled(running == nil && (state.prefersMacBuild(item)
                        ? state.macPlayUnavailable(item) : state.busy || state.isRunningNow(item)))
                }
            }
            ToolbarItemGroup(placement: .automatic) {
                if bottle != nil {
                    Button { openWindow(id: GameSettingsWindow.sceneID, value: item.pinID?.uuidString ?? item.id) } label: {
                        Label(L("Game settings"), systemImage: "gearshape").labelStyle(.iconOnly)
                    }
                    .help(L("Game settings"))
                }
                if let url = steamURL { ShareLink(item: url) }
            }
        }
        .task(id: "\(item.id)|\(item.installed)|\(item.installedOnMac)|epic") {
            // Read off the main thread: legendary's metadata and install records are JSON files.
            // Epic names a cloud save folder per build, so it's the installed build's that counts.
            let saves = EpicSaves(store: state.epicStore), app = item.epicAppName
            let windows = item.installed, mac = item.installedOnMac
            let found = await Task.detached {
                app.map { ((windows && saves.supportsCloudSaves($0)) || (mac && saves.supportsCloudSaves($0, mac: true)), saves.savePath($0)) }
            }.value
            epicCloudSaves = found?.0 ?? false
            epicSaveFolder = found?.1
        }
        // Read again whenever a sync ends (AppState.savesSynced).
        .task(id: "\(item.id)|\(state.savesSynced)") {
            lastSynced = await syncedAt()
        }
        .task(id: storeAppID) {
            storeDetails = nil
            expandedDescription = false
            guard let appID = storeAppID else { loadingDetails = false; return }
            loadingDetails = true
            let language: SteamGameDetailsStore.Language = Locale.preferredLanguages.first?.hasPrefix("fr") == true ? .french : .english
            let details = await SteamGameDetailsStore.shared.details(appID: appID, language: language)
            guard !Task.isCancelled else { return }
            storeDetails = details
            loadingDetails = false
        }
        .task(id: "\(item.id)|\(item.installed)|\(item.installedOnMac)|cloud") {
            cloudSetup = nil; cloudSetupAsked = false; macSyncedSaves = []
            guard item.source == .gog, item.installedAnywhere else { return }
            let setup = await state.gogCloudSetup(for: item)
            if let setup, let mac = item.gogID.flatMap({ state.gogMacInstalled[$0] }) {
                macSyncedSaves = await Task.detached {
                    setup.mac.filter { GOGSaves.resolveMac($0.template, installFolder: mac.folder, gameID: mac.id) != nil }
                }.value
            }
            cloudSetup = setup
            cloudSetupAsked = true
        }
        // How much room it takes: the store's estimate before an install, the folders after.
        // All three at once, each shown as it comes: a store's answer takes seconds.
        .task(id: "\(item.id)|\(item.installed)|\(item.installedOnMac)") {
            sizes = nil; windowsEstimate = nil; macEstimate = nil; estimatesDone = false
            let item = item
            let wantsWindows = !item.installed && [.gog, .epic, .steam].contains(item.source)
            let wantsMac = hasMacVersion && !item.installedOnMac
            // A size saved earlier shows at once; one older than a day is checked again quietly.
            if wantsWindows { windowsEstimate = state.savedEstimate(for: item, mac: false) }
            if wantsMac { macEstimate = state.savedEstimate(for: item, mac: true) }
            await withTaskGroup(of: Void.self) { group in
                if item.installedAnywhere {
                    group.addTask { @MainActor in sizes = await state.installedSizes(for: item) }
                }
                if wantsWindows, windowsEstimate == nil || state.estimateIsStale(for: item, mac: false) {
                    let refresh = windowsEstimate != nil
                    group.addTask { @MainActor in
                        if let fresh = await state.downloadEstimate(for: item, mac: false, refresh: refresh) { windowsEstimate = fresh }
                    }
                }
                if wantsMac, macEstimate == nil || state.estimateIsStale(for: item, mac: true) {
                    let refresh = macEstimate != nil
                    group.addTask { @MainActor in
                        if let fresh = await state.downloadEstimate(for: item, mac: true, refresh: refresh) { macEstimate = fresh }
                    }
                }
            }
            estimatesDone = true
        }
        // Which account Steam is signed in to, for accountNote. Only that is read here: the install
        // records and accounts are already in the app's state. Read with more than one account
        // only, again every few seconds while Steam runs (switching accounts happens in Steam),
        // and once more when it starts or quits.
        .task(id: accountWatch) {
            let watch = accountWatch
            guard let name = watch.bottle, watch.severalAccounts,
                  let bottle = state.bottles.first(where: { $0.name == name }) else { return }
            while !Task.isCancelled {
                let user = await Task.detached { SteamAccounts.signedIn(bottleURL: bottle.url) }.value
                let read = ActiveUserRead(bottle: name, user: user)
                if read != activeUserRead { activeUserRead = read }
                guard watch.running else { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var productHeader: some View {
        ProductPageHeader(title: state.displayTitle(item), subtitle: storeDetails?.genres.first ?? item.source.displayName) {
            GameIcon(game: item, size: 96)
                .overlay {
                    if iconDropTargeted {
                        RoundedRectangle(cornerRadius: 22).strokeBorder(Color.accentColor, lineWidth: 2)
                    }
                }
                .onDrop(of: [.image], isTargeted: $iconDropTargeted) { state.acceptCoverDrop($0, for: item) }
        } actions: {
            playRow
        }
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.frame(in: .scrollView).maxY > 24
        } action: { headerVisible = $0 }
    }

    private func quickPlay() {
        if let running { state.stopSession(running) }
        else { state.play(item) }
    }

    private var factsStrip: some View {
        VStack(spacing: 10) {
            Divider()
            HStack(alignment: .top, spacing: 0) {
                fact(L("Compatibility"), verdictLabel(entry?.status)?.0 ?? L("Not verified"), symbol: "checkmark.shield")
                if let genre = storeDetails?.genres.first {
                    fact(L("Category"), genre, symbol: "gamecontroller")
                }
                if let developer = storeDetails?.developers.first {
                    fact(L("Developer"), developer, symbol: "person.crop.square")
                }
                fact(L("Source"), item.source.displayName, symbol: "bag")
                if item.source != .pin || item.installed {
                    fact(L("Size"), summarySize, symbol: "internaldrive")
                }
            }
            Divider()
        }
    }

    private func fact(_ label: String, _ value: String, symbol: String) -> some View {
        VStack(spacing: 5) {
            Text(label).font(.caption.weight(.semibold)).textCase(.uppercase).lineLimit(2)
                .foregroundStyle(.secondary)
            Image(systemName: symbol).font(.title2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(value).font(.subheadline).lineLimit(2)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var platforms: some View {
        HStack(spacing: 16) {
            if hasMacVersion || item.installedOnMac || storeDetails?.supportsMac == true {
                Label("Mac", systemImage: "laptopcomputer")
            }
            if item.installed || storeDetails?.supportsWindows == true {
                Label("Windows", systemImage: "desktopcomputer")
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.secondary)
    }

    private var compatibility: some View {
        VStack(alignment: .leading, spacing: 14) {
            Divider()
            sectionTitle(L("Compatibility"))
            verdictBlock
            if let macBuild {
                macBlock(macBuild)
            } else if state.macListed(item) || item.installedOnMac, item.source == .gog || item.source == .epic {
                storeMacBlock
            } else if let outdated = GamePageCopy.outdatedMacBuild(appInfo: item.steamAppID.flatMap { state.macAppInfoByAppID[$0] }, entry: entry) {
                Label(L(outdated), systemImage: "apple.logo").font(.callout).foregroundStyle(.secondary)
            }
            if item.installed, !blocked {
                DisclosureGroup(isExpanded: $showLaunchDetails) {
                    launchDetails
                } label: {
                    ClickableDisclosureLabel(title: L("Launch details"), isExpanded: $showLaunchDetails)
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
    }

    /// A sync that worked shows nothing else, so the setting says when the last one was; not
    /// while sync is turned off for the game (`on` false), when no sync runs.
    @ViewBuilder private func lastSyncedLine(on: Bool) -> some View {
        if on, let lastSynced {
            Text(String(format: L("Last synced: %@"), Self.syncedFormatter.string(from: lastSynced)))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// "Today at 10:50", "Yesterday at 21:04", or the date.
    private static let syncedFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium; f.timeStyle = .short; f.doesRelativeDateFormatting = true
        return f
    }()

    /// This install's last sync, read off the main thread (the stores keep it in JSON files).
    private func syncedAt() async -> Date? {
        switch item.source {
        case .gog:
            guard let game = item.bottleName.flatMap({ name in state.gogInstalledByBottle[name]?.first { $0.id == item.gogID } }) else { return nil }
            let saves = GOGSaves(store: state.gogStore)
            return await Task.detached { saves.lastSynced(game) }.value
        case .epic:
            guard let app = item.epicAppName, let path = state.epicInstalls[app] ?? state.epicMacInstalls[app] else { return nil }
            let saves = EpicSaves(store: state.epicStore), install = URL(fileURLWithPath: path, isDirectory: true)
            return await Task.detached { saves.lastSynced(app, install: install) }.value
        default:
            return nil
        }
    }

    /// An Epic game's cloud-save setting, in its Cloud saves row: the one place it shows, for a
    /// Windows build and a Mac-only install alike (a Mac build's page has no game settings).
    @ViewBuilder private func epicCloudControls(_ app: String) -> some View {
        Toggle(L("Sync saves with Epic"), isOn: Binding(
            get: { !state.epicCloudSavesOff.contains(app) }, set: { state.epicSetCloudSaves($0, for: app) }))
            .toggleStyle(.checkbox).controlSize(.small).disabled(!state.epicSignedIn)
        if let epicSaveFolder {
            Text(String(format: L("Saves sync from %@."), (epicSaveFolder.path as NSString).abbreviatingWithTildeInPath))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        lastSyncedLine(on: !state.epicCloudSavesOff.contains(app))
    }

    private var libraryInfo: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            sectionTitle(L("Information"))
            row(L("Source"), item.source.displayName)
            if let details = storeDetails {
                if !details.developers.isEmpty { row(L("Developer"), details.developers.joined(separator: ", ")) }
                if !details.publishers.isEmpty { row(L("Publisher"), details.publishers.joined(separator: ", ")) }
                if !details.genres.isEmpty { row(L("Category"), details.genres.joined(separator: ", ")) }
                if let date = details.releaseDate { row(L("Release date"), date) }
            }
            if item.source != .pin || item.installed {
                row(hasMacVersion ? L("Size (Windows)") : L("Size"), windowsSize)
            }
            if hasMacVersion {
                row(L("Size (Mac)"), macSize)
            }
            let owners = state.steamOwners(for: item)
            if let owners, (state.steamAccountsByBottle[item.bottleName ?? ""]?.count ?? 0) > 1 { steamAccountRow(owners) }
            if let note = accountNote(owners) {
                VStack(alignment: .leading, spacing: 6) {
                    row(L("Installed by"), note.installedBy.displayName)
                    if let other = note.otherAccount {
                        Label(String(format: note.signedInNow
                                     ? L("Steam is signed in as %@. That account may not have access to this game.")
                                     : L("Steam last signed in as %@. That account may not have access to this game."),
                                     other.displayName),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(HB.warn)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, Self.rowLabelWidth + 12)   // under the row's value
                    }
                }
            }
            if item.source == .steam || item.source == .epic || (item.source == .gog && item.installedAnywhere), !cloudSaveLines.isEmpty { cloudSavesRow }
            if let saves = sizes?.saves {
                row(item.source == .steam ? L("Steam Cloud saves") : L("Saves"), Self.bytes(saves))
            }
            if let played = item.lastPlayed {
                row(L("Last played"), played.formatted(date: .abbreviated, time: .shortened))
            }
            // Hiding keeps the game and its settings, it only leaves the library's grid and the
            // installed row (highball#445).
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(L("Library")).font(.caption).foregroundStyle(.secondary).frame(width: Self.rowLabelWidth, alignment: .leading)
                if state.isHidden(item) {
                    Text(L("Hidden")).font(.callout)
                    Button(L("Show in library")) { state.setHidden(false, for: item) }.controlSize(.small)
                } else {
                    Button(L("Hide from library")) { state.setHidden(true, for: item) }.controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var steamURL: URL? {
        storeAppID.flatMap { URL(string: "https://store.steampowered.com/app/\($0)/") }
    }

    @ViewBuilder private func aboutGame(width: CGFloat) -> some View {
        if let steamURL {
            let wide = width >= 600
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                              : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            layout {
                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle(L("About this game"))
                    if let details = storeDetails, !details.summary.isEmpty || !details.description.isEmpty {
                        storeDescription(details)
                    } else if loadingDetails {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L("Loading game information…")).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                storeLinks(steamURL, wide: wide)
                    .frame(width: wide ? min(width * 0.26, 220) : nil, alignment: .trailing)
            }
            .frame(maxWidth: .infinity, alignment: wide ? .trailing : .leading)
        }
    }

    private func storeDescription(_ details: SteamGameDetails) -> some View {
        let summary = details.summary.isEmpty ? details.description : details.summary
        let hasMore = !details.description.isEmpty
            && (details.description != summary || (details.summary.isEmpty && summary.count > 180))
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: expandedDescription && hasMore ? details.description : summary)
                .lineLimit(hasMore && !expandedDescription ? 3 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if hasMore {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { expandedDescription.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(expandedDescription ? L("Show less") : L("Read more"))
                        Image(systemName: expandedDescription ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
            }
        }
    }

    private func storeLinks(_ steamURL: URL, wide: Bool) -> some View {
        VStack(alignment: wide ? .trailing : .leading, spacing: 8) {
            Link(destination: steamURL) { Label(L("View on Steam"), systemImage: "arrow.up.right") }
            if let developer = storeDetails?.developers.first {
                Text(verbatim: developer).foregroundStyle(.secondary)
            }
            if let website = storeDetails?.website {
                Link(destination: website) { Label(L("Website"), systemImage: "safari") }
            }
            if let appID = storeAppID, let support = URL(string: "https://help.steampowered.com/wizard/HelpWithGame/?appid=\(appID)") {
                Link(destination: support) { Label(L("Steam Support"), systemImage: "questionmark.circle") }
            }
        }
        .font(.callout)
        .multilineTextAlignment(wide ? .trailing : .leading)
    }

    private var verdictColor: Color {
        switch entry?.status {
        case "verified-local": return HB.good
        case let s? where s.hasPrefix("blocked-"): return HB.bad
        case nil: return .secondary
        default: return HB.amber
        }
    }

    private var verdictBlock: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(verdictColor).frame(width: 8, height: 8).padding(.top, 7)
            VStack(alignment: .leading, spacing: 3) {
                Text(verdict.headline).font(.title3.weight(.semibold))
                if let detail = verdict.detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var macBuild: GamePageCopy.MacBuild? {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let os = v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
        return GamePageCopy.macBuild(state.macSteamBuild(for: item), entry: entry, myChip: state.machineChip, macOS: os)
    }

    /// A native Mac build on Steam: what it is, why it matters, what it needs. Above the verdict,
    /// which is about the Windows build.
    private func macBlock(_ copy: GamePageCopy.MacBuild) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "apple.logo").foregroundStyle(.secondary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text(copy.headline).font(.callout.weight(.semibold))
                Text(copy.detail).font(.callout).foregroundStyle(.secondary)
                // This Mac only next to what the build asks for: the verdict below already names the chip.
                if let requirements = copy.requirements {
                    Text(requirements).font(.callout).foregroundStyle(.secondary)
                    Text(copy.yourMac).font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    macButton
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
    }

    /// A Mac version GOG's or Epic's catalog lists (LibraryItem.macListed): the purchase includes
    /// it, and the store's own app or site hands it out. Listed is not proven: an old 32-bit Mac
    /// build no longer runs, and neither catalog says which.
    private var storeMacBlock: some View {
        let gog = item.source == .gog
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "apple.logo").foregroundStyle(.secondary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text(gog ? L("Your GOG purchase includes a Mac version") : L("Your Epic purchase includes a Mac version"))
                    .font(.callout.weight(.semibold))
                if gog, let game = item.gogID.flatMap({ state.gogMacInstalled[$0] }) {
                    if let note = Self.archNote(game.arch) {
                        Text(note).font(.callout).foregroundStyle(game.arch == .only32Bit ? HB.warn : .secondary)
                    }
                    HStack(spacing: 10) {
                        Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([game.app ?? game.folder]) }
                        Button(L("Move the Mac version to the Trash…")) { state.pendingGOGMacTrash = item }.disabled(state.busy || state.isRunningNow(item))
                    }
                    .controlSize(.small).padding(.top, 2)
                } else if gog {
                    // With the Windows build installed the play row offers that one; the Mac one is here.
                    if item.installed {
                        HStack(spacing: 8) {
                            Button(L("Install the Mac version")) { state.installOnMac(item) }.controlSize(.small).disabled(state.busy)
                            estimateText(macEstimate)
                        }
                        .padding(.top, 2)
                    }
                } else if let folder = state.macFolder(for: item) {
                    // Epic's Mac build, installed through legendary; its processor read once per refresh.
                    let arch = item.epicAppName.flatMap { state.epicMacArch[$0] } ?? .unknown
                    if let note = Self.archNote(arch) {
                        Text(note).font(.callout).foregroundStyle(arch == .only32Bit ? HB.warn : .secondary)
                    }
                    HStack(spacing: 10) {
                        Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                        Button(L("Remove the Mac version…")) { state.pendingEpicMacUninstall = item }.disabled(state.busy || state.isRunningNow(item))
                    }
                    .controlSize(.small).padding(.top, 2)
                } else if item.installed {
                    // Epic keeps one build per game: from the Windows one, a switch.
                    HStack(spacing: 8) {
                        Button(L("Switch to the Mac version…")) { state.installOnMac(item) }.controlSize(.small).disabled(state.busy || state.isRunningNow(item))
                        estimateText(macEstimate)
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
    }

    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    /// How the game saves, said as what it does, with an explanation a click away: Steam Cloud's
    /// and Epic's cloud from their own data, GOG's per installed version from its settings.
    private var cloudSavesRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(L("Cloud saves")).font(.caption).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(cloudSaveLines, id: \.self) { Text($0).font(.callout).fixedSize(horizontal: false, vertical: true) }
                if item.source == .epic, epicCloudSaves, let app = item.epicAppName { epicCloudControls(app) }
                if let id = item.gogID { lastSyncedLine(on: !state.gogSettings.cloudSavesOff.contains(id)) }
            }
            Button { showCloudHelp = true } label: { Image(systemName: "info.circle") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help(L("How this game's saves sync"))
                .popover(isPresented: $showCloudHelp, arrowEdge: .trailing) { cloudSavesHelp }
        }
    }

    private var cloudSaveLines: [String] {
        switch item.source {
        case .steam:
            // Nothing until an environment's Steam has listed the game: a Steam for Mac game, or
            // the moment before the owned refresh lands, is one Highball cannot say about.
            guard let cloud = item.steamAppID.flatMap({ state.steamCloudByAppID[$0] }) else { return [] }
            return [cloud ? L("Steam syncs this game's saves with Steam Cloud, for whichever account plays it.")
                          : L("This game keeps its own saves, on this Mac or with its publisher's service.")]
        case .epic:
            // Nothing until Epic's library lists the game, as for Steam.
            guard let game = state.epicOwned.first(where: { $0.app_name == item.epicAppName }) else { return [] }
            guard game.cloudSaves else { return [L("This game keeps its own saves, on this Mac or with its publisher's service.")] }
            // Highball syncs whichever build is installed when that build names a cloud save folder
            // (epicCloudSaves); before an install, the toggle and sign-in decide.
            let installed = item.installed || item.installedOnMac
            let syncing = (!installed || epicCloudSaves) && state.epicSignedIn && !state.epicCloudSavesOff.contains(game.app_name)
            return [syncing ? L("This game's saves sync with Epic's cloud before and after you play.")
                            : L("Epic's cloud keeps this game's saves when Epic's own launcher plays it. Played from Highball, they stay on this Mac.")]
        default: break
        }
        guard cloudSetupAsked else { return [L("Checking…")] }
        guard let setup = cloudSetup, let id = item.gogID else {
            switch state.gogCloudMiss(for: item) {
            case .noClientID: return [L("GOG keeps no cloud saves for this game.")]
            case .notFound: return []
            case .unreachable, nil: return [L("Highball could not reach GOG to see how this game saves.")]
            }
        }
        let syncing = !state.gogSettings.cloudSavesOff.contains(id)
        func line(_ folders: [GOGSaves.Location], synced: String, own: String) -> String {
            folders.isEmpty ? own : syncing ? synced : L("Kept on this Mac: Sync saves with GOG, under Game settings, syncs them.")
        }
        var lines: [String] = []
        if item.installed {
            lines.append(line(setup.windows, synced: L("The Windows version's saves sync with GOG's cloud before and after you play."),
                              own: L("The game handles the Windows version's saves; some games sync them with GOG's cloud themselves while comet runs.")))
        }
        if item.installedOnMac {
            // GOG names Mac folders none of which is clearly the game's own: nothing syncs them.
            lines.append(!setup.mac.isEmpty && macSyncedSaves.isEmpty
                ? L("GOG names a folder for the Mac version's saves that other apps may share, so Highball does not sync it: the saves stay on this Mac.")
                : line(macSyncedSaves, synced: L("The Mac version's saves sync with GOG's cloud before and after you play."),
                       own: L("The game handles the Mac version's saves; some games sync them with GOG's cloud themselves while comet runs.")))
        }
        return lines
    }

    /// How the game's store syncs saves; for GOG, the two ways and the folders this game's covers.
    @ViewBuilder private var cloudSavesHelp: some View {
        switch item.source {
        case .steam:
            VStack(alignment: .leading, spacing: 10) {
                Text(L("How Steam Cloud works")).font(.headline)
                Text(L("Steam syncs a game's saves with Steam Cloud itself, before and after you play, for the account signed in to Steam. Highball starts the game through Steam, so nothing changes. The Steam Cloud saves row is Steam's copy on this Mac."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(16).frame(width: 380, alignment: .leading)
        case .epic:
            VStack(alignment: .leading, spacing: 10) {
                Text(L("How Epic's cloud saves work")).font(.headline)
                Text(L("Epic's launcher syncs a game's saves with Epic's cloud when the game sets a cloud save folder for that version."))
                    .font(.callout).foregroundStyle(.secondary)
                Text(L("Before Play, newer saves come down from Epic's cloud, after this Mac's are backed up; when the game ends, this Mac's go back up. If both changed since the last sync, Highball asks which to keep."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(16).frame(width: 380, alignment: .leading)
        default:
            gogCloudSavesHelp
        }
    }

    /// The two ways GOG syncs saves, and the folders this game's file sync covers.
    private var gogCloudSavesHelp: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("How saves sync with GOG")).font(.headline)
            Text(L("GOG syncs saves in one of two ways, chosen per game and per version.")).font(.callout)
            Text(L("Folder sync: GOG names the folders a game saves in, and Highball copies them to and from GOG's cloud before and after you play, as GOG Galaxy does. When both copies changed, Highball asks which one to keep."))
                .font(.callout).foregroundStyle(.secondary)
            Text(L("The game's own sync: some games send their saves to GOG's cloud themselves, through GOG's game kit. With Highball that works while comet runs beside the game, and the game says so when it syncs, as Cyberpunk 2077 does."))
                .font(.callout).foregroundStyle(.secondary)
            let folders = ((cloudSetup.map { item.installed ? $0.windows : [] } ?? []) + (item.installedOnMac ? macSyncedSaves : [])).map(\.template)
            if !folders.isEmpty {
                Text(L("Folders this game syncs")).font(.caption.weight(.semibold)).padding(.top, 2)
                ForEach(folders, id: \.self) { Text(verbatim: $0).font(.caption.monospaced()).textSelection(.enabled) }
            }
        }
        .padding(16).frame(width: 380, alignment: .leading)
    }

    /// A native Mac version exists: Steam's (MacSteamBuild), or one GOG or Epic lists.
    private var hasMacVersion: Bool { state.offersMacVersion(item) }

    private var summarySize: String {
        let useMac = item.installedOnMac || (!item.installed && hasMacVersion)
        if useMac && item.installedOnMac {
            return sizes?.macGame.map(Self.bytes) ?? macSize
        }
        if !useMac && item.installed {
            if item.sizeOnDisk > 0 { return Self.bytes(item.sizeOnDisk) }
            return sizes?.game.map(Self.bytes) ?? windowsSize
        }
        let estimate = useMac ? macEstimate : windowsEstimate
        return estimate?.disk.map(Self.bytes) ?? Self.beforeInstall(estimate, done: estimatesDone)
    }

    /// The Windows build (or the program): on disk when installed, the store's figure before.
    private var windowsSize: String {
        if item.installed {
            if item.sizeOnDisk > 0 { return String(format: L("Uses %@ of space"), Self.bytes(item.sizeOnDisk)) }
            if let game = sizes?.game { return String(format: L("Uses %@ of space"), Self.bytes(game)) }
            return sizes == nil ? L("Measuring…") : L("Unknown")
        }
        return Self.beforeInstall(windowsEstimate, done: estimatesDone)
    }

    private var macSize: String {
        if item.installedOnMac {
            if let mac = sizes?.macGame { return String(format: L("Uses %@ of space"), Self.bytes(mac)) }
            return sizes == nil ? L("Measuring…") : L("Unknown")
        }
        return Self.beforeInstall(macEstimate, done: estimatesDone)
    }

    /// "Takes 2.18 GB of space (301.8 MB to download)" before an install: the room on the Mac
    /// first, the compressed transfer second. "Checking…" while the store is
    /// asked, "Unknown" when it could not say, never a blank.
    static func beforeInstall(_ estimate: DownloadEstimate?, done: Bool) -> String {
        guard let estimate, estimate.disk != nil || estimate.download != nil else { return done ? L("Unknown") : L("Checking…") }
        switch (estimate.disk, estimate.download) {
        case let (disk?, download?): return String(format: L("Takes %@ of space (%@ to download)"), bytes(disk), bytes(download))
        case let (disk?, nil): return String(format: L("Takes %@ of space"), bytes(disk))
        case let (nil, download?): return String(format: L("%@ to download"), bytes(download))
        default: return L("Unknown")
        }
    }

    /// The same figure beside an install button, so the choice is made knowing the room it takes.
    @ViewBuilder private func estimateText(_ estimate: DownloadEstimate?) -> some View {
        if let estimate, estimate.download != nil || estimate.disk != nil {
            Text(Self.beforeInstall(estimate, done: true)).font(.callout).foregroundStyle(.secondary)
        }
    }

    /// What an installed Mac build's executable says about running here (MacBinaryArch).
    static func archNote(_ arch: MacBinaryArch) -> String? {
        switch arch {
        case .native: L("Built for Apple silicon: runs natively.")
        case .intelOnly: L("Built for Intel Macs: runs through Rosetta.")
        case .only32Bit: L("A 32-bit build, which current macOS can't run. Play the Windows version instead.")
        case .unknown: nil
        }
    }

    /// Only when the Windows build is the installed one: otherwise the play row already offers
    /// the Mac build (Play on Mac, Install on Mac).
    @ViewBuilder private var macButton: some View {
        if item.installed, !item.installedOnMac {
            Button(state.steamForMacInstalled ? L("Install on Mac") : L("Get Steam for Mac")) { state.installOnMac(item) }
                .controlSize(.small)
        }
    }

    private func primaryActionLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
    }

    private var playRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let running {
                Button { state.stopSession(running) } label: { primaryActionLabel(L("Stop"), symbol: "stop.fill") }
                    .buttonStyle(StoreActionStyle())
                TimelineView(.periodic(from: .now, by: 15)) { ctx in
                    Text(ActivityText.minutes(since: running.started, now: ctx.date)
                            .map { String(format: L("Running for %d min"), $0) } ?? L("Running"))
                        .font(.callout).foregroundStyle(HB.good)
                }
            } else if state.prefersMacBuild(item) {
                // The native build first; a Windows copy in a bottle stays one click away.
                Button { state.playOnMac(item) } label: {
                    primaryActionLabel(L("Play on Mac"), symbol: "play.fill")
                }
                .buttonStyle(StoreActionStyle())
                .disabled(state.macPlayUnavailable(item))
                if item.installed {
                    // Not while the Mac build Highball started runs: one build at a time.
                    Button(L("Play the Windows version")) { state.play(item, windowsBuild: true) }
                        .controlSize(.large).disabled(state.busy || blocked || state.isRunningNow(item))
                }
            } else if item.installed {
                Button { state.play(item) } label: {
                    primaryActionLabel(L("Play"), symbol: "play.fill")
                }
                .buttonStyle(StoreActionStyle())
                .disabled(state.busy || blocked || state.isRunningNow(item))
                if item.installedOnMac {
                    // The row put the Windows build first (a Mac build missing content); the Mac one stays a click away.
                    Button(L("Play on Mac")) { state.playOnMac(item) }.controlSize(.large)
                        .disabled(state.macPlayUnavailable(item))
                } else if blocked {
                    Text(entry?.status == "blocked-publisher" ? L("Its publisher stops it on macOS on purpose.")
                         : L("Its anti-cheat does not run on macOS."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else if item.source == .gog || item.source == .epic, state.macListed(item), !item.installedOnMac {
                // A Mac version is listed: that's the install on offer, the Windows one a click away.
                Button { state.installOnMac(item) } label: { primaryActionLabel(L("Install the Mac version"), symbol: "apple.logo") }
                    .buttonStyle(StoreActionStyle()).disabled(state.busy)
                Button(L("Install the Windows version instead")) { state.install(item) }
                    .buttonStyle(.link).font(.callout).disabled(state.busy)
            } else if item.source == .epic, item.installedOnMac {
                // Epic keeps one build per game, and this Mac one is not played (32-bit, or the
                // database row says it is not the one to play): the way out is the Windows build,
                // which takes its place.
                Text(item.epicAppName.flatMap { state.epicMacArch[$0] } == .only32Bit
                     ? L("This Mac version is 32-bit, which current macOS can't run.")
                     : L("Highball's game database says this Mac version is not the one to play: the Windows version is."))
                    .font(.callout).foregroundStyle(HB.warn)
                Button(L("Switch to the Windows version…")) { state.pendingEpicWindowsSwitch = item }
                    .controlSize(.large).disabled(state.busy || state.isRunningNow(item))
            } else if item.source == .epic || item.source == .gog {
                Button { state.install(item) } label: { primaryActionLabel(L("Install"), symbol: "arrow.down") }
                    .buttonStyle(StoreActionStyle())
                    .disabled(state.busy)
            } else if item.source == .steam, !steamHasManifest, state.macSteamBuild(for: item) != nil {
                // A native build exists: that's the install on offer; the Windows one is the
                // way around it, not the default.
                Button { state.installOnMac(item) } label: {
                    primaryActionLabel(state.steamForMacInstalled ? L("Install on Mac") : L("Get Steam for Mac"), symbol: "apple.logo")
                }
                .buttonStyle(StoreActionStyle())
                Button(L("Install the Windows version instead")) { state.install(item) }
                    .buttonStyle(.link).font(.callout).disabled(state.busy || blocked)
            } else if item.source == .steam, !steamHasManifest {
                // Owned, never installed here (highball#199): Steam's own dialog takes it from here.
                Button { state.install(item) } label: { primaryActionLabel(L("Install"), symbol: "arrow.down") }
                    .buttonStyle(StoreActionStyle())
                    .disabled(state.busy)
            } else if item.source == .steam {
                Text(L("Not downloaded yet. Install it from the Steam window.")).font(.callout).foregroundStyle(.secondary)
                if let b = bottle ?? state.defaultBottle { Button(L("Open Steam")) { state.showSteam(in: b) }.controlSize(.large) }
            } else {
                Text(L("Not installed.")).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func localizedWillDo(_ line: GamePageCopy.WillDo) -> String {
        guard let recipe = fixRecipe, recipe.isOptIn else { return line.text }
        if line.text == "Keep the \(recipe.title) fix you applied under Game settings" {
            return String(format: L("Keep the %@ fix you applied under Game settings"), recipe.title)
        }
        if line.text == "Leave the optional \(recipe.title) fix alone; it is under Game settings for when the notes say your Mac needs it" {
            return String(format: L("Leave the optional %@ fix alone; it is under Game settings for when the notes say your Mac needs it"), recipe.title)
        }
        return line.text
    }

    private var launchDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Next to Play on Mac, "Play" alone would read as the Mac build's.
            HB.eyebrow(state.prefersMacBuild(item) ? L("When you play the Windows version, Highball will") : L("When you press Play, Highball will"))
            ForEach(Array(willDo.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: line.done ? "checkmark" : (line.cost == nil ? "checkmark" : "hourglass"))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(line.cost == nil || line.done ? HB.good : HB.amber)
                        .frame(width: 14)
                    Text(localizedWillDo(line)).font(.callout)
                    if let cost = line.cost {
                        Text(cost).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            if let held = GamePageCopy.rowRendererHeldBack(entry, bottleRenderer: bottle?.settings.renderer ?? .dxvk,
                                                           explicit: bottle?.settings.rendererExplicit ?? false,
                                                           gameOverride: state.rendererOverride(for: item),
                                                           needsDirect3D12: item.installed && state.programNeedsDirect3D12(item)),
               let engine = bottle.flatMap({ state.engine(for: $0) }), held.availability(in: engine) == .available {
                Button(String(format: L("Use %@ for this game"), GamePageCopy.plainName(held))) {
                    state.setRendererOverride(held, for: item.id)
                }
                .controlSize(.small).padding(.top, 2)
            }
            if let entry, entry.notes != nil || entry.provenance != nil || entry.rendererResults?.isEmpty == false {
                DisclosureGroup(isExpanded: $showWhy) {
                    whyExplanation
                } label: {
                    ClickableDisclosureLabel(title: L("Why these settings?"), isExpanded: $showWhy)
                }
            }
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var whyExplanation: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let notes = entry?.notes { Text(notes).font(.callout) }
            if let p = entry?.provenance {
                Text(p).font(.caption).foregroundStyle(.secondary)
            }
            if let results = entry?.rendererResults, !results.isEmpty {
                ForEach(results.keys.sorted(), id: \.self) { key in
                    if let r = results[key] {
                        Text("\(key.uppercased()): \(r.verdict)\(r.detail.map { ", \($0)" } ?? "")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Whose Steam game this is, by profile name, and why Highball thinks so; the menu sets it.
    /// Shown with more than one account on its Steam, also when Highball has no sign of whose it is
    /// (SteamAccounts.Owners), so the player can say.
    private func steamAccountRow(_ owners: SteamAccounts.Owners) -> some View {
        // The accounts of this game's own Steam: another environment's are no answer here.
        let accounts = state.steamAccountsByBottle[item.bottleName ?? ""] ?? []
        let names = owners.reason == .unknown ? [L("Any account")]
            : owners.accounts.compactMap { state.steamAccountName($0) }.sorted()
        let why: String = switch owners.reason {
        case .chosen: L("set by you")
        case .installed: L("installed it")
        case .added: L("signed in when it was added")
        case .unknown: L("no sign of whose it is")
        }
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(L("Account")).font(.caption).foregroundStyle(.secondary).frame(width: Self.rowLabelWidth, alignment: .leading)
            Menu {
                // A checkmark on the player's own pick.
                let picked = owners.reason == .chosen ? owners.accounts : nil
                ForEach(accounts, id: \.id) { account in
                    Button { state.setSteamOwners([account.id], for: item) } label: {
                        if picked == [account.id] { Label(account.displayName, systemImage: "checkmark") } else { Text(account.displayName) }
                    }
                }
                Button { state.setSteamOwners(Set(accounts.map(\.id)), for: item) } label: {
                    if accounts.count > 1, picked == Set(accounts.map(\.id)) { Label(L("Every account here"), systemImage: "checkmark") } else { Text(L("Every account here")) }
                }
                Divider()
                Button(L("Let Highball guess")) { state.setSteamOwners(nil, for: item) }
            } label: {
                Text(names.joined(separator: ", ")).font(.callout)
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            .help(L("Whose Steam game this is. Highball goes by who installed it and who was signed in when it appeared; pick one to set it."))
            Text(why).font(.caption).foregroundStyle(.secondary)
        }
    }

    static let rowLabelWidth: CGFloat = 110

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.caption).foregroundStyle(.secondary).frame(width: Self.rowLabelWidth, alignment: .leading)
            Text(value).font(.callout).textSelection(.enabled)
        }
    }
}
