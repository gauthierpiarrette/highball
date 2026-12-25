import SwiftUI
import HighballKit

/// App preferences apply across games and environments.
struct GeneralPane: View {
    @Environment(AppState.self) private var state
    @AppStorage(UpdateChannels.betaDefaultsKey) private var betaUpdates = false
    @AppStorage(AchievementToast.enabledDefaultsKey) private var achievementPopups = true
    @AppStorage(AppState.relaunchDefaultsKey) private var relaunchMacGames = false

    var body: some View {
        @Bindable var state = state
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PreferenceSection(title: L("Mac games")) {
                    if state.steamForMacInstalled || !state.includeMacSteam {
                        PreferenceToggle(title: L("Show games from Steam for Mac"),
                                         detail: L("If both versions are installed, Play opens the Mac version."),
                                         isOn: $state.showMacSteamGames)
                        Divider()
                    }
                    PreferenceToggle(title: L("Open GOG and Epic Mac games through Highball"),
                                     detail: L("Highball restarts games opened elsewhere for GOG achievements, cloud saves or Epic sign-in. This only happens while Highball is open and idle."),
                                     isOn: $relaunchMacGames)
                }
                PreferenceSection(title: L("Game activity")) {
                    PreferenceToggle(title: L("Share game activity with Discord"),
                                     detail: L("Show what you’re playing while both apps are open."),
                                     isOn: $state.discordSharingEnabled)
                    Divider()
                    PreferenceToggle(title: L("Show GOG achievement pop-ups"),
                                     detail: L("Play a sound and briefly show a badge when you unlock an achievement."),
                                     isOn: $achievementPopups, preview: state.previewAchievementPopup)
                }
                ShortcutFolderPreferences()
                PreferenceSection(title: L("Highball updates")) {
                    PreferenceToggle(title: L("Get beta builds"),
                                     detail: L("Beta versions arrive early and may be less stable. If you opt out, you’ll keep your build until a newer stable release."),
                                     isOn: $betaUpdates)
                        .onChange(of: betaUpdates) { _, on in
                            if on { (NSApp.delegate as? AppDelegate)?.updaterController.updater.checkForUpdatesInBackground() }
                        }
                }
            }
            .padding(28)
            .frame(maxWidth: 820)
        }
    }
}

private struct ShortcutFolderPreferences: View {
    @Environment(AppState.self) private var state

    var body: some View {
        PreferenceSection(title: L("Mac shortcut folder"),
                          subtitle: L("New game and launcher shortcuts go here. Existing shortcuts stay where you put them.")) {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text(verbatim: (state.shortcutFolder.path as NSString).abbreviatingWithTildeInPath)
                        .font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "folder").foregroundStyle(HB.amber)
                }
                HStack {
                    Button(L("Choose folder…")) { state.chooseShortcutFolder() }
                    Button(L("Use default folder")) { state.shortcutFolderPath = nil }
                        .disabled(state.shortcutFolderPath == nil)
                }
            }
            .padding(.vertical, 12)
        }
    }
}

private extension AppState {
    var showMacSteamGames: Bool {
        get { includeMacSteam }
        set { setIncludeMacSteam(newValue) }
    }
}

private struct PreferenceToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var preview: (() -> Void)?

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(title, isOn: $isOn)
                    .toggleStyle(.checkbox)
                    .fontWeight(.medium)
                    .tint(HB.amber)
                    .accessibilityHint(detail)
                Text(detail)
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.leading, 21)
                    .accessibilityHidden(true)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let preview { Button(L("Preview"), action: preview).controlSize(.small) }
        }
        .padding(.vertical, 12)
    }
}
