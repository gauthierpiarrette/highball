import SwiftUI
import HighballKit

struct AddGamesView: View {
    var body: some View {
        let launchers: [StoreApp] = [.battleNet, .ea, .ubisoft, .rockstar].filter { $0.recipe != nil }
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                catalog(L("Game stores"), apps: [.steam, .epic, .gog])
                if !launchers.isEmpty { catalog(L("Launchers"), apps: launchers) }
                catalog(L("From your Mac"), apps: [.windowsProgram])
                Link(L("Check the compatibility database"), destination: URL(string: "https://gethighball.com/database/")!)
                    .font(.callout)
            }
            .padding(28)
            .frame(maxWidth: 1320)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(L("Store"))
        .navigationDestination(for: StoreApp.self) { app in StoreAppPage(app: app) }
    }

    private func catalog(_ title: String, apps: [StoreApp]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 252), spacing: 24)], alignment: .leading, spacing: 0) {
                ForEach(apps) { app in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 10) {
                            NavigationLink(value: app) {
                                HStack(spacing: 10) {
                                    StoreAppIcon(app: app, size: 48)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(app.title).font(.headline).lineLimit(2)
                                        Text(app.subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            StoreAppAction(app: app)
                        }
                        .frame(minHeight: 75)
                        Divider().padding(.leading, 58)
                    }
                }
            }
        }
    }
}

private enum StoreApp: String, Identifiable {
    case steam, epic, gog, battleNet = "battle-net", ea = "ea-app", ubisoft = "ubisoft-connect", rockstar
    case windowsProgram

    var id: String { rawValue }
    var recipe: Recipe? { AppState.recipe(rawValue) }

    var title: String {
        switch self {
        case .steam: "Steam"
        case .epic: "Epic Games"
        case .gog: "GOG"
        case .battleNet: "Battle.net"
        case .ea: "EA app"
        case .ubisoft: "Ubisoft Connect"
        case .rockstar: "Rockstar Games Launcher"
        case .windowsProgram: L("Windows program")
        }
    }

    var subtitle: String {
        switch self {
        case .steam: L("Windows Steam client")
        case .epic, .gog: L("Connect your game library")
        case .windowsProgram: L("Open a local installer or game")
        default: L("Windows game launcher")
        }
    }

    var description: String {
        switch self {
        case .steam: L("Install games through the Windows Steam client.")
        case .epic: L("Connect your Epic account to see and download your games.")
        case .gog: L("Connect your GOG account to see and download your games.")
        case .windowsProgram: L("Choose an .exe, .msi or .bat file, or drop it on this window.")
        case .battleNet: L("Install the Battle.net client to sign in and manage your Blizzard games.")
        case .ea: L("Install the EA app to sign in and access games in your EA library.")
        case .ubisoft: L("Ubisoft Connect is the Windows launcher for your Ubisoft games.")
        case .rockstar: L("Install the Rockstar Games Launcher to sign in and access your Rockstar games.")
        }
    }

    var symbol: String {
        switch self {
        case .steam: "gamecontroller.fill"
        case .epic: "e.square.fill"
        case .gog: "g.circle.fill"
        case .battleNet: "network"
        case .ea: "e.circle.fill"
        case .ubisoft: "u.circle.fill"
        case .rockstar: "star.fill"
        case .windowsProgram: "terminal"
        }
    }

    var macBundleID: String? {
        switch self {
        case .steam: MacSteam.bundleID
        case .epic: "com.epicgames.EpicGamesLauncher"
        case .gog: "com.gog.galaxy"
        case .battleNet: "net.battle.app"
        default: nil
        }
    }

    /// The Icon Composer asset name and SVG fallback; nil for the Windows program entry.
    var brandIconName: String? {
        switch self {
        case .steam: "steam"
        case .epic: "epicgames"
        case .gog: "gogdotcom"
        case .battleNet: "battledotnet"
        case .ea: "ea"
        case .ubisoft: "ubisoft"
        case .rockstar: "rockstargames"
        case .windowsProgram: nil
        }
    }

    var color: Color {
        switch self {
        case .steam: Color(red: 0.13, green: 0.37, blue: 0.56)
        case .epic: Color(white: 0.26)
        case .gog: Color(red: 0.49, green: 0.25, blue: 0.64)
        case .battleNet: Color(red: 0.13, green: 0.45, blue: 0.76)
        case .ea: Color(red: 0.77, green: 0.23, blue: 0.28)
        case .ubisoft: Color(red: 0.27, green: 0.39, blue: 0.67)
        case .rockstar: Color(red: 0.67, green: 0.36, blue: 0.06)
        case .windowsProgram: Color(red: 0.22, green: 0.42, blue: 0.38)
        }
    }
}

private struct StoreAppIcon: View {
    let app: StoreApp
    let size: CGFloat
    @State private var appIcon: NSImage?
    @State private var brandIcon: NSImage?

    var body: some View {
        Group {
            if let appIcon {
                Image(nsImage: appIcon).resizable().scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: size * 0.23)
                    .fill(app.color.gradient)
                    .overlay {
                        if let brandIcon {
                            Image(nsImage: brandIcon)
                                .resizable().scaledToFit()
                                .frame(width: size * 0.6, height: size * 0.6)
                        } else {
                            Image(systemName: app.symbol).font(.system(size: size * 0.44, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: app) {
            appIcon = app.macBundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
                .map { NSWorkspace.shared.icon(forFile: $0.path) }
                ?? app.brandIconName.flatMap { Bundle.main.image(forResource: NSImage.Name($0)) }
            guard appIcon == nil else {
                brandIcon = nil
                return
            }
            brandIcon = app.brandIconName.flatMap { name in
                Bundle.main.url(forResource: name, withExtension: "svg", subdirectory: "StoreIcons")
                    .flatMap { NSImage(contentsOf: $0) }
            }
        }
    }
}

private struct StoreAppPage: View {
    @Environment(AppState.self) private var state
    let app: StoreApp
    @State private var headerVisible = true

    var body: some View {
        let recipe = app.recipe
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                ProductPageHeader(title: app.title, subtitle: app.subtitle) {
                    StoreAppIcon(app: app, size: 96)
                } actions: {
                    StoreAppAction(app: app)
                }
                .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).maxY > 24 } action: { headerVisible = $0 }
                if let blocked = recipe?.blocked, !state.launcherInstalled(app.id) {
                    Label(L(blocked.reason), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                } else if let flaky = recipe?.flaky {
                    Label(L(flaky.reason), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                Divider()
                Text(L("About")).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(app.description).font(.body)
                if let issues = recipe?.knownIssues, !issues.isEmpty {
                    Divider()
                    Text(L("Known issues")).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    ForEach(issues.indices, id: \.self) { index in
                        let issue = issues[index]
                        VStack(alignment: .leading, spacing: 5) {
                            Text(L(issue.symptom)).font(.headline)
                            if let fix = issue.fix { Text(L(fix)).foregroundStyle(.secondary) }
                        }
                    }
                }
                if app == .steam, !state.otherSteamBottles.isEmpty {
                    Menu(L("Steam in another environment")) {
                        ForEach(state.otherSteamBottles, id: \.name) { bottle in
                            Button(bottle.name) { state.showSteam(in: bottle) }
                        }
                    }
                    .disabled(state.busy)
                }
            }
            .padding(28)
            .frame(maxWidth: 1000, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(app.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !headerVisible { StoreAppAction(app: app) }
            }
        }
    }
}

private struct StoreAppAction: View {
    @Environment(AppState.self) private var state
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let app: StoreApp

    private var title: String {
        switch app {
        case .steam: return state.defaultSteamBottle == nil ? L("Get") : L("Open")
        case .epic: return state.epicSignedIn ? L("Manage…") : L("Connect")
        case .gog: return state.gogSignedIn ? L("Manage…") : L("Connect")
        case .windowsProgram: return L("Choose a file…")
        default:
            if state.launcherInstalled(app.id) { return L("Open") }
            return app.recipe?.blocked == nil ? L("Get") : L("Unavailable")
        }
    }

    var body: some View {
        let installing = state.busy && state.applyingRecipe?.id == app.id
        let title = title
        let managingAccount = (app == .epic && state.epicSignedIn) || (app == .gog && state.gogSignedIn)
        Button(action: perform) {
            Group {
                if installing {
                    ProgressView().controlSize(.small)
                } else {
                    Text(title).lineLimit(1)
                }
            }
            .frame(minWidth: 40)
            .id(installing ? "progress" : title)
            .transition(.opacity)
        }
        .buttonStyle(StoreActionStyle())
        .disabled(!managingAccount && (state.busy || state.bottles.isEmpty || title == L("Unavailable")))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: title)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: installing)
        .accessibilityLabel(installing ? String(format: L("Installing %@"), app.title) : "\(title) — \(app.title)")
    }

    private func perform() {
        switch app {
        case .steam:
            if let bottle = state.defaultSteamBottle { state.showSteam(in: bottle) }
            else { state.installSteam() }
        case .epic: state.showEpicSignIn = true
        case .gog: state.showGOGSignIn = true
        case .windowsProgram: state.chooseProgramToRun()
        default:
            let short = BottleView.launcherMeta.first { $0.id == app.id }?.short ?? app.title
            state.openOrInstallLauncher(app.id, short: short)
        }
    }
}

struct StoreActionStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 12).padding(.vertical, 5)
            .foregroundStyle(enabled ? Color.primary : Color.secondary)
            .background {
                Capsule().fill(Color.primary.opacity(configuration.isPressed ? 0.20 : 0.10))
            }
            .overlay {
                Capsule().strokeBorder(Color.primary.opacity(0.06))
            }
            .opacity(enabled ? 1 : 0.7)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.21), value: configuration.isPressed)
    }
}

/// Navigation pages need an explicit Escape shortcut even when no control has keyboard focus.
struct PageCancelShortcut: View {
    let action: () -> Void

    var body: some View {
        Button(L("Done"), action: action)
            .keyboardShortcut(.cancelAction)
            .hidden()
            .accessibilityHidden(true)
    }
}
