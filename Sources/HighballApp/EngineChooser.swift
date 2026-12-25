import AppKit
import SwiftUI
import HighballKit

/// Displays the engine selected for a new environment.
struct EngineSummary: View {
    let choice: EngineChoice?
    let isDefault: Bool

    var body: some View {
        if let choice {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: choice.displayName).font(.headline).textSelection(.enabled)
                if choice.displayName != choice.id {
                    Text(verbatim: choice.id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                EngineChoiceDetails(choice: choice, isDefault: isDefault)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(L("No engine is installed yet. Reinstall Highball, or restart it to finish setup."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct EngineChoiceDetails: View {
    let choice: EngineChoice
    let isDefault: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if choice.arch != nil {
                Text(choice.arch == "arm64" ? L("Native Apple silicon") : L("Runs through Rosetta"))
                    .foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { EngineChoiceBadges(choice: choice, isDefault: isDefault) }
                VStack(alignment: .leading, spacing: 4) { EngineChoiceBadges(choice: choice, isDefault: isDefault) }
            }
            if !choice.supported, let floor = choice.minMacOS {
                Text(String(format: L("This engine requires macOS %@ or later."), floor)).foregroundStyle(HB.amber)
            }
        }.font(.caption)
    }
}

private struct EngineChoiceBadges: View {
    let choice: EngineChoice
    let isDefault: Bool

    var body: some View {
        Text(choice.missing ? L("Missing") : choice.installed ? L("Installed") : L("Download"))
        if !choice.installed, !choice.missing, choice.downloadBytes > 0 {
            Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(choice.downloadBytes), countStyle: .file))
        }
        if isDefault { Text(L("Default")) }
        if choice.custom { Text(L("Custom")) }
        if choice.channel == EngineChannels.preview { Text(L("Preview")) }
        if choice.channel == EngineChannels.beta { Text(L("Beta")) }
    }
}

/// Creation keeps the selected engine as a draft until the user applies it.
struct EngineChooser: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let onSelect: (String) -> Void
    @State private var draftID: String
    @AppStorage(EngineStore.showOlderRevisionsKey) private var showOlderRevisions = false

    init(selectionID: String, onSelect: @escaping (String) -> Void) {
        self.onSelect = onSelect
        _draftID = State(initialValue: selectionID)
    }

    var body: some View {
        let choices = state.engineChoices(selectedID: draftID, allRevisions: showOlderRevisions)
        let selected = choices.first { $0.id == draftID }
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Choose an engine")).font(.title2.bold())
            Text(L("Choose what this environment will run with."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    EngineChoiceList(choices: choices, selection: $draftID, defaultID: state.defaultEngine?.id)
                    if !choices.contains(where: { $0.selectable && $0.id != draftID }) {
                        Text(L("No other compatible engines are available for this Mac."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle(L("Show older engine revisions"), isOn: $showOlderRevisions)
                }.padding(2)
            }
            .frame(maxHeight: 390)
            EngineChooserActivity()
            HStack {
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L("Use engine")) {
                    guard let selected, selected.selectable else { return }
                    onSelect(selected.id)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.busy || selected?.selectable != true)
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}

private struct EngineChoiceList: View {
    let choices: [EngineChoice]
    @Binding var selection: String
    let defaultID: String?

    var body: some View {
        VStack(spacing: 8) {
            ForEach(choices) { choice in
                EngineChoiceRow(choice: choice, selected: choice.id == selection,
                                isDefault: choice.id == defaultID) {
                    selection = choice.id
                    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                         userInfo: [.announcement: String(format: L("Selected engine: %@"), choice.displayName), .priority: NSAccessibilityPriorityLevel.medium.rawValue])
                }
            }
        }
    }
}

private struct EngineChoiceRow: View {
    let choice: EngineChoice
    let selected: Bool
    let isDefault: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle").padding(.top, 2).accessibilityHidden(true)
                EngineSummary(choice: choice, isDefault: isDefault)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? HB.amber.opacity(0.12) : HB.card))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? HB.amber : HB.cardStroke))
        }
        .buttonStyle(.plain)
        .disabled(!choice.selectable)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct EnvironmentEnginePicker: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let engineID: String
    let bottleName: String
    @AppStorage(EngineStore.showOlderRevisionsKey) private var showOlderRevisions = false
    @State private var newEnvironmentEngine: EngineChoice?

    var body: some View {
        let choices = state.engineChoices(currentID: engineID, allRevisions: showOlderRevisions)
        let current = choices.first { $0.id == engineID }
        Picker(L("Engine"), selection: Binding(
            get: { engineID },
            set: { id in
                guard !state.busy, id != engineID,
                      let choice = choices.first(where: { $0.id == id }), choice.selectable else { return }
                if choice.requiresNewEnvironment {
                    newEnvironmentEngine = choice
                } else {
                    // The main window hosts the switch review, progress and any error.
                    dismiss()
                    MainWindow.ensureOpen()
                    state.engineTransition = .init(bottleName: bottleName, targetID: choice.id)
                }
            }
        )) {
            ForEach(choices) { choice in
                Text(verbatim: label(for: choice))
                    .tag(choice.id)
                    .disabled(!choice.selectable)
            }
        }
        .pickerStyle(.menu)
        .disabled(state.busy)
        .sheet(item: $newEnvironmentEngine) { choice in
            CreateBottleSheet(engineID: choice.id, suggestedName: state.availableEnvironmentName(bottleName + " - " + choice.displayName),
                              sourceEnvironment: bottleName)
        }

        Toggle(L("Show older engine revisions"), isOn: $showOlderRevisions)
        if current?.installed == false {
            Button(L("Install again")) { state.reinstallEngine(engineID) }
                .disabled(state.busy || current?.supported != true)
        }
        Text(L("Changing the engine affects every program in this environment. You’ll review the switch before anything changes."))
            .font(.caption).foregroundStyle(.secondary)
    }

    private func label(for choice: EngineChoice) -> String {
        var details: [String] = []
        if choice.missing { details.append(L("Missing")) }
        else if !choice.installed { details.append(L("Download")) }
        if choice.custom { details.append(L("Custom")) }
        if choice.requiresNewEnvironment { details.append(L("Requires a new environment")) }
        if !choice.supported, let floor = choice.minMacOS {
            details.append(String(format: L("This engine requires macOS %@ or later."), floor))
        }
        let name = choice.displayName == choice.id ? choice.id : "\(choice.displayName) · \(choice.id)"
        guard !details.isEmpty else { return name }
        return "\(name) (\(details.joined(separator: " · ")))"
    }
}

/// Keep ongoing work visible while the chooser is open for inspection.
private struct EngineChooserActivity: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if state.busy {
            HStack {
                ProgressView().controlSize(.small)
                Text(L(state.busyTitle)).font(.caption)
                Spacer()
                if let stop = state.busyStop { Button(stop.label) { state.stopBusy() } }
            }
        }
    }
}
