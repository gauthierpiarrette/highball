import SwiftUI
import HighballKit

/// One picker for an environment's graphics mode (canvas "Advanced: Settings"). Automatic
/// means the compatibility database decides per game, with the environment's own mode for games
/// without a verdict; picking a mode makes it explicit, and recipes then leave it alone. Automatic again gives the
/// environment the mode a fix's renderer step asked for in the meantime (BottleSettings.useAutomaticRenderer).
struct GraphicsModePicker: View {
    @Environment(AppState.self) private var state
    let bottle: Bottle

    private var live: Bottle { state.bottles.first { $0.name == bottle.name } ?? bottle }
    // Listed when the engine ships it, licence accepted or not: picking it with the licence
    // still to accept makes the next Play ask for it, in context (highball#138: the option
    // was hidden until then and the reporter could not find it).
    private var d3dmetalAvailable: Bool { state.engine(for: live).map { Renderer.d3dmetal.availability(in: $0) != .notShipped } ?? false }
    private var vkd3dAvailable: Bool { state.engine(for: live)?.rendererDir("vkd3d") != nil }

    /// nil = Automatic.
    private var selection: Binding<Renderer?> {
        Binding(get: { live.settings.rendererExplicit ? live.settings.renderer : nil },
                set: { newValue in
                    var copy = live
                    if let r = newValue { copy.settings.renderer = r; copy.settings.rendererExplicit = true }
                    else { copy.settings.useAutomaticRenderer() }
                    state.update(copy)
                })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Picker(L("Graphics mode"), selection: selection) {
                    Text(L("Automatic")).tag(Renderer?.none)
                    Text(GamePageCopy.plainName(.dxmt)).tag(Renderer?.some(.dxmt))
                    Text(GamePageCopy.plainName(.dxvk)).tag(Renderer?.some(.dxvk))
                    if vkd3dAvailable { Text(GamePageCopy.plainName(.vkd3d)).tag(Renderer?.some(.vkd3d)) }
                    if d3dmetalAvailable { Text(GamePageCopy.plainName(.d3dmetal)).tag(Renderer?.some(.d3dmetal)) }
                    Text(GamePageCopy.plainName(.wined3d)).tag(Renderer?.some(.wined3d))
                }
                .labelsHidden().frame(maxWidth: 260)
            }
            Text(live.settings.rendererExplicit
                 ? String(format: L("%@ for every game in this environment, whatever the database says. A game that only has DirectX 12 still gets a mode that has it."), GamePageCopy.plainName(live.settings.renderer))
                 : String(format: L("The mode verified for each game; %@ for games without a verdict."), GamePageCopy.plainName(live.settings.renderer)))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Installed Windows components as chips, with Add for the rest (canvas "Windows components").
struct WindowsComponentsRow: View {
    @Environment(AppState.self) private var state
    let bottle: Bottle

    var body: some View {
        let live = state.bottles.first { $0.name == bottle.name } ?? bottle
        let tweaks = AppState.tweakRecipes()
        let installed = tweaks.filter { live.settings.recipes.contains($0.id) || state.tweakIsInstalled($0, in: live) }
        let missing = tweaks.filter { r in !installed.contains { $0.id == r.id } }
        ChipFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(installed, id: \.id) { r in
                Label(r.title, systemImage: "checkmark").font(.caption.weight(.medium))
                    .lineLimit(1)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(HB.good.opacity(0.18))).foregroundStyle(HB.good)
            }
            if installed.isEmpty { Text(L("None yet")).font(.caption).foregroundStyle(.secondary) }
            if !missing.isEmpty {
                Menu {
                    ForEach(missing, id: \.id) { r in
                        Button(r.title) { state.applyRecipe(r.id, to: live) }
                    }
                } label: { Text(L("Add")).font(.caption) }
                .menuStyle(.borderlessButton).fixedSize().disabled(state.busy)
            }
        }
    }
}

private struct ChipFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrange(proposal: proposal, subviews: subviews)
        let itemProposal = ProposedViewSize(width: bounds.width, height: nil)
        for (subview, origin) in zip(subviews, layout.origins) {
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                anchor: .topLeading,
                proposal: itemProposal
            )
        }
    }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> FlowWrap.Arrangement {
        let itemProposal = ProposedViewSize(width: proposal.width, height: nil)
        let sizes = subviews.map { $0.sizeThatFits(itemProposal) }
        return FlowWrap.arrange(
            sizes: sizes,
            maxWidth: proposal.width,
            horizontalSpacing: horizontalSpacing,
            verticalSpacing: verticalSpacing
        )
    }
}
