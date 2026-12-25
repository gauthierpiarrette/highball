import SwiftUI
import HighballKit

/// Highball chooses the default for new environments. Each existing environment
/// has its own engine, so selecting a row here must never switch it.
struct EnginePane: View {
    @Environment(AppState.self) private var state
    @State private var removing: InstalledEngine?
    @State private var sizes: [String: String] = [:]

    var body: some View {
        if let engine = state.defaultEngine {
            let removable = state.removableEngines
            let unusedIDs = Set(removable.map(\.id))
            let used = state.engines.filter { $0.id != engine.id && !unusedIDs.contains($0.id) }
            let update = state.engineUpdate
            let names = Dictionary(grouping: state.bottles, by: \.settings.engineID).mapValues { $0.map(\.name) }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PreferenceSection(title: L("Default engine"),
                                      subtitle: L("Highball uses Wine to run Windows games on your Mac. New environments start with this version.")) {
                        InstalledEngineRow(engine: engine, users: names[engine.id] ?? [], isDefault: true,
                                           upToDate: update == nil && engine.id == AppState.bundledManifestID)
                            .id(engine.id)
                        if let update {
                            Divider()
                            EngineUpdateRow(update: update, repair: update.id == engine.id)
                        }
                        if update?.id != engine.id, engine.ships("d3dmetal") {
                            Divider()
                            DirectXSupportRow(engine: engine)
                        }
                    }
                    if !used.isEmpty || !removable.isEmpty {
                        PreferenceSection(title: L("Other installed engines")) {
                            ForEach(used, id: \.id) { other in
                                InstalledEngineRow(engine: other, users: names[other.id] ?? [], isDefault: false)
                                if other.id != used.last?.id || !removable.isEmpty { Divider() }
                            }
                            ForEach(removable, id: \.id) { unused in
                                InstalledEngineRow(engine: unused, users: [], isDefault: false, size: sizes[unused.id]) {
                                    removing = unused
                                }
                                if unused.id != removable.last?.id { Divider() }
                            }
                        }
                    }
                    if !state.bottles.isEmpty {
                        HStack(spacing: 16) {
                            Text(L("To switch engines, open an environment’s settings and choose Advanced."))
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button(L("Open Environments")) { state.settingsTab = .environments }
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: 820)
            }
            .task(id: removable.map(\.root)) {
                // Walk unused engines one at a time, away from the main thread.
                sizes = [:]
                for unused in removable {
                    let root = unused.root
                    let bytes = await Task.detached(priority: .utility) { EngineStore.diskBytes(of: root) }.value
                    guard !Task.isCancelled else { return }
                    if bytes > 0 {
                        sizes[unused.id] = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                    }
                }
            }
            .confirmationDialog(String(format: L("Remove %@?"), removing?.manifest.settingsTitle ?? ""),
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { target in
                Button(L("Remove"), role: .destructive) { state.removeEngine(target.id) }.disabled(state.busy)
                Button(L("Cancel"), role: .cancel) {}
            } message: { target in
                Text(String(format: L("No environment uses %@. Highball can download it again if a game needs it."), target.id))
            }
        } else if let missing = state.homeUnavailable {
            // The engines are on a drive that is not connected, not missing (#24).
            ContentUnavailableView(L("Your Highball folder is not connected"), systemImage: "externaldrive.badge.questionmark",
                                   description: Text(String(format: L("Highball keeps its engines and environments in %@, and that location is not available right now. Connect the drive and relaunch, or go back to the default location on this Mac."), missing.path)))
        } else {
            ContentUnavailableView(L("No engine installed"), systemImage: "gearshape.2",
                                   description: Text(L("Finish setup in the main Highball window to run Windows games.")))
        }
    }
}

private extension EngineManifest {
    // Older manifests list their components after the name and omit the revision.
    // Keep revisions distinct in the list and the complete name in Details.
    var settingsTitle: String {
        guard let separator = displayName.range(of: " + "),
              let revision = EngineManifest.revision(of: id) else { return displayName }
        return "\(displayName[..<separator.lowerBound]) r\(revision)"
    }
}

private struct InstalledEngineRow: View {
    @Environment(AppState.self) private var state
    let engine: InstalledEngine
    let users: [String]
    let isDefault: Bool
    var upToDate = false
    var size: String? = nil
    var remove: (() -> Void)? = nil
    @State private var expanded = false

    private var usage: String {
        if let name = users.first, users.count == 1 {
            return String(format: L("Used by the “%@” environment"), name)
        }
        if users.count > 1 { return String(format: L("Used by %d environments"), users.count) }
        if isDefault { return L("No environments use this engine yet.") }
        if let size { return String(format: L("Unused · %@"), size) }
        return L("Unused")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: isDefault ? "gearshape.2.fill" : "shippingbox")
                    .font(.system(size: isDefault ? 24 : 17))
                    .foregroundStyle(isDefault ? HB.amber : .secondary)
                    .frame(width: 38, height: 38)
                    .background(HB.amber.opacity(isDefault ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(engine.manifest.settingsTitle)
                        .font(isDefault ? .title2.weight(.semibold) : .body.weight(.medium))
                        .textSelection(.enabled)
                    Text(usage).font(.callout).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if upToDate {
                    Label(L("Up to date"), systemImage: "checkmark.circle.fill").foregroundStyle(HB.good).fixedSize()
                }
                if let remove {
                    Button(L("Remove…"), role: .destructive, action: remove)
                        .disabled(state.busy)
                        .accessibilityLabel(String(format: L("Remove %@…"), engine.manifest.settingsTitle))
                }
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Text(L("Details"))
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold))
                    }
                    .frame(minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(String(format: L("Details for %@"), engine.manifest.settingsTitle))
                .accessibilityLabel(String(format: L("Details for %@"), engine.manifest.settingsTitle))
                .accessibilityValue(expanded ? L("Expanded") : L("Collapsed"))
            }
            if expanded { EngineDetails(engine: engine, users: users).padding(.leading, 52) }
        }
        .padding(.vertical, isDefault ? 14 : 10)
    }
}

private struct EngineDetails: View {
    let engine: InstalledEngine
    let users: [String]

    var body: some View {
        let renderers: [Renderer] = [.dxmt, .dxvk, .d3dmetal, .vkd3d]
        let layers = renderers.filter { engine.rendererDir($0.rawValue) != nil }.map(GamePageCopy.plainName)
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
            GridRow {
                Text(L("Engine ID")).foregroundStyle(.secondary)
                Text(engine.id).monospaced()
            }
            if engine.manifest.settingsTitle != engine.manifest.displayName {
                GridRow {
                    Text(L("Full name")).foregroundStyle(.secondary)
                    Text(engine.manifest.displayName)
                }
            }
            if users.count > 1 {
                GridRow {
                    Text(L("Environments")).foregroundStyle(.secondary)
                    Text(users.formatted(.list(type: .and).locale(Locale(identifier: L10n.currentLanguage.rawValue))))
                }
            }
            GridRow {
                Text(L("Wine build")).foregroundStyle(.secondary)
                Text(engine.displayName)
            }
            if !layers.isEmpty {
                GridRow {
                    Text(L("Graphics layers")).foregroundStyle(.secondary)
                    Text(layers.formatted(.list(type: .and).locale(Locale(identifier: L10n.currentLanguage.rawValue))))
                }
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct EngineUpdateRow: View {
    @Environment(AppState.self) private var state
    let update: EngineManifest
    let repair: Bool

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: repair ? "wrench.and.screwdriver" : "arrow.down.circle")
                .font(.title2).foregroundStyle(HB.amber).frame(width: 38).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(repair ? L("Some engine files are missing") : String(format: L("%@ is available"), update.settingsTitle))
                    .fontWeight(.medium)
                Text(repair ? L("Reinstall the engine to restore its files.") : L("Your existing environments keep their version of Wine."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { state.updateEngine() } label: {
                Text(repair ? L("Reinstall engine") : L("Update engine"))
                    .foregroundStyle(.black).fontWeight(.medium)
            }
            .buttonStyle(.borderedProminent)
            .tint(HB.amber)
            .disabled(state.busy)
            .help(update.id)
        }
        .padding(.vertical, 11)
    }
}

private struct DirectXSupportRow: View {
    @Environment(AppState.self) private var state
    @State private var showLicense = false
    let engine: InstalledEngine

    var body: some View {
        let available = engine.rendererDir("d3dmetal") != nil
        HStack(spacing: 14) {
            Image(systemName: "display").font(.title2).foregroundStyle(.secondary)
                .frame(width: 38).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("DirectX 12 support")).fontWeight(.medium)
                Text(available ? L("Games can use Apple’s D3DMetal graphics layer.") : L("Accept Apple’s license to enable D3DMetal for games that need it."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if available {
                Label(L("Available"), systemImage: "checkmark.circle.fill").foregroundStyle(HB.good).fixedSize()
            } else {
                Button(L("Review license…")) {
                    state.licenseEngine = engine
                    state.loadGPTKLicense()
                    showLicense = true
                }
                .disabled(state.busy)
                .sheet(isPresented: $showLicense) { GPTKLicenseSheet() }
            }
        }
        .padding(.vertical, 11)
    }
}
