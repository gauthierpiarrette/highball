import Observation
import SwiftUI
import HighballKit

// The library's list layout (library.layout = "list"): the games the cover grid shows, one row each,
// with columns from what LibraryItem and the game database already hold. Title is first and fixed, with
// the game's cover; the other columns can be hidden, and dragged into another order by their headings. A
// click on a heading sorts by it. The list is its own bounded scroll view with the heading pinned, so no
// vertical scroller measures its rows. Its controls, Sort by and Columns, sit on the library's heading row
// (LibraryListControls). LibraryView owns the sort settings and the sorted order; this file draws them.
// Everything persists in library.* keys.

/// The library's two layouts over the same games.
enum LibraryLayout: String {
    case grid, list
}

/// A column of the list, in its default order. Title is always first and cannot be hidden.
enum LibraryColumn: String, CaseIterable {
    case title, store, environment, installed, lastPlayed, size, verified

    var header: String {
        switch self {
        case .title: L("Title")
        case .store: L("Store")
        case .environment: L("Environment")
        case .installed: L("Installed")
        case .lastPlayed: L("Last played")
        case .size: L("Size on disk")
        case .verified: L("Verified")
        }
    }

    /// How this column's sort reads in the Sort by menu, ascending and descending.
    func sortName(ascending: Bool) -> String {
        switch self {
        case .title, .store, .environment, .verified: ascending ? L("A–Z") : L("Z–A")
        case .installed: ascending ? L("not installed first") : L("installed first")
        case .lastPlayed: ascending ? L("oldest") : L("newest")
        case .size: ascending ? L("smallest") : L("largest")
        }
    }

    /// Fixed widths, so each heading sits over its cells. The default columns fit the window's minimum
    /// width: 820 points less the library's 56 points of padding is 764, and the default table takes
    /// 220 + 74 + 96 + 96 + 84 = 570 for its cells, 5 gaps of 12 (one after each cell), the 28-point Play slot
    /// and 24 of padding: 682. The Russian labels need wider status and date cells. Keep the
    /// default row at 758 points by taking a little width from the title.
    private static let wideLabels = L10n.currentLanguage == .ru

    var width: CGFloat {
        switch self {
        case .title: Self.wideLabels ? 184 : 220
        case .store: 74
        case .environment: 120
        case .installed: Self.wideLabels ? 140 : 96
        case .lastPlayed: Self.wideLabels ? 124 : 96
        case .size: Self.wideLabels ? 112 : 84
        case .verified: Self.wideLabels ? 124 : 84
        }
    }

    /// Hidden until the player shows them, so the default table fits the window's minimum width.
    static let hiddenByDefault: [LibraryColumn] = [.environment, .size]
    /// The stored form of `hiddenByDefault`: what the setting starts from, and what Reset returns to.
    static var hiddenDefaultText: String { hiddenByDefault.map(\.rawValue).joined(separator: ",") }

    /// The non-title columns in their order: the stored one, then any column it leaves out.
    static func order(in text: String) -> [LibraryColumn] {
        let stored = text.split(separator: ",").compactMap { LibraryColumn(rawValue: String($0)) }
        var seen = Set<LibraryColumn>()
        return (stored + allCases).filter { $0 != .title && seen.insert($0).inserted }
    }

    static func hidden(in text: String) -> Set<LibraryColumn> {
        Set(text.split(separator: ",").compactMap { LibraryColumn(rawValue: String($0)) })
    }

    /// The columns on screen, Title first, in their order.
    static func visible(order text: String, hidden hiddenText: String) -> [LibraryColumn] {
        let hiddenSet = hidden(in: hiddenText)
        return [.title] + order(in: text).filter { !hiddenSet.contains($0) }
    }

    /// The one sort in force, for the order, the chevron and the click. A stored column that is hidden falls
    /// back to Title, ascending, so the direction stored with it cannot apply to Title.
    static func effectiveSort(_ sort: LibraryColumn, ascending: Bool, hidden: Set<LibraryColumn>) -> (column: LibraryColumn, ascending: Bool) {
        hidden.contains(sort) ? (.title, true) : (sort, ascending)
    }

    /// The stored order with `dragged` placed before `target`, the rest moving along. Title neither moves nor is moved.
    static func moved(_ text: String, _ dragged: LibraryColumn, before target: LibraryColumn) -> String {
        guard dragged != target, dragged != .title else { return text }
        var columns = order(in: text)
        columns.removeAll { $0 == dragged }
        guard let index = columns.firstIndex(of: target) else { return text }
        columns.insert(dragged, at: index)
        return join(columns)
    }

    /// The stored order with `column` swapped with its neighbour `step` places away (-1 up, 1 down).
    static func moved(_ text: String, _ column: LibraryColumn, by step: Int) -> String {
        var columns = order(in: text)
        guard let index = columns.firstIndex(of: column), columns.indices.contains(index + step) else { return text }
        columns.swapAt(index, index + step)
        return join(columns)
    }

    private static func join(_ columns: [LibraryColumn]) -> String {
        columns.map(\.rawValue).joined(separator: ",")
    }
}

/// One entry of the Sort by menu: a visible column in one direction, the same sort a heading click sets.
struct LibrarySortChoice: Hashable {
    let column: LibraryColumn
    let ascending: Bool

    var label: String { "\(column.header) (\(column.sortName(ascending: ascending)))" }
}

/// The sizes on disk the list shows, from what Highball already holds in memory and never from disk: Steam's
/// own manifest size for the Windows build (LibraryItem.sizeOnDisk), else Steam for Mac's record for the Mac
/// build, each only for the build the row's Installed cell names. Epic has no size here: legendary's record
/// holds a patch's payload after an update, not the full size. A game with none has no size ("—").
/// AppState.installedSizes walks the disk.
@MainActor
struct LibrarySizes {
    /// Steam for Mac's sizes by app id, built once per body, not searched per row.
    private let macSteam: [Int: Int64]

    init(state: AppState) {
        macSteam = Dictionary(state.macSteamGames.filter { $0.sizeOnDisk > 0 }.map { ($0.appid, $0.sizeOnDisk) },
                              uniquingKeysWith: { first, _ in first })
    }

    /// The size the list shows for a game, or nil when none is known. The cell and the sort key both read it.
    func size(for item: LibraryItem) -> Int64? {
        if item.installed { return item.sizeOnDisk > 0 ? item.sizeOnDisk : nil }
        guard item.installedOnMac, let appid = item.steamAppID else { return nil }
        return macSteam[appid]
    }
}

/// What the list's order reads, per game: the sort key and the title that breaks ties. Equatable, so
/// LibraryView can reuse the last order while nothing it depends on has changed.
@MainActor
struct LibrarySortInput: Equatable {
    struct Row: Equatable {
        let item: LibraryItem
        let title: String
        let key: Key
    }
    /// `unknown` is a game with no value for the column (no size): it sorts last whichever way the list runs.
    enum Key: Equatable { case text(String), number(Double), unknown }

    let column: LibraryColumn
    let ascending: Bool
    let rows: [Row]

    /// The games with their sort keys read once, for the given sort.
    static func make(_ items: [LibraryItem], column: LibraryColumn, ascending: Bool, sizes: LibrarySizes, state: AppState) -> LibrarySortInput {
        LibrarySortInput(column: column, ascending: ascending, rows: items.map { item in
            let title = folded(state.displayTitle(item))
            return Row(item: item, title: title, key: key(item, column: column, title: title, sizes: sizes, state: state))
        })
    }

    /// The games in the order the input asks for. Equal keys fall back to the title, in either direction,
    /// so a column's ties keep the same order when it is sorted descending.
    static func items(_ input: LibrarySortInput) -> [LibraryItem] {
        input.rows.sorted { a, b in
            if a.key != b.key {
                // Unknown keys go last in both directions, so only a known key can come before one.
                if a.key == .unknown || b.key == .unknown { return b.key == .unknown }
                return input.ascending ? before(a.key, b.key) : before(b.key, a.key)
            }
            return a.title < b.title
        }.map(\.item)
    }

    /// Case and accents ignored, so "Éléments" sorts among the E's.
    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func key(_ item: LibraryItem, column: LibraryColumn, title: String, sizes: LibrarySizes, state: AppState) -> Key {
        switch column {
        case .title: .text(title)
        case .store: .text(item.source.rawValue)
        case .environment: .text(folded(item.bottleName ?? ""))
        case .installed: .number(item.installedAnywhere ? 1 : 0)
        case .lastPlayed: .number(item.lastPlayed?.timeIntervalSince1970 ?? -.infinity)
        case .size: sizes.size(for: item).map { Key.number(Double($0)) } ?? .unknown
        case .verified: .text(verdictLabel(state.gameDB.entry(for: item)?.status)?.0 ?? "")
        }
    }

    private static func before(_ a: Key, _ b: Key) -> Bool {
        switch (a, b) {
        case let (.text(x), .text(y)): x < y
        case let (.number(x), .number(y)): x < y
        default: false
        }
    }
}

/// The last sorted order and the input it came from, kept by LibraryView across layout switches.
struct LibraryListCache {
    let input: LibrarySortInput
    let items: [LibraryItem]
}

/// The list's controls on the library's heading row: Sort by, which sorts as a heading click does, and the
/// Columns popover, which shows, hides and reorders columns (drag handles, or the arrows for a pointer-free way).
struct LibraryListControls: View {
    @Binding var sortColumn: LibraryColumn
    @Binding var sortAscending: Bool
    @Binding var columnOrder: String
    @Binding var hiddenColumns: String
    @State private var showingColumns = false

    private var hiddenSet: Set<LibraryColumn> { LibraryColumn.hidden(in: hiddenColumns) }
    private var columns: [LibraryColumn] { LibraryColumn.order(in: columnOrder) }

    var body: some View {
        HStack(spacing: 8) {
            sortMenu
            Button { showingColumns.toggle() } label: {
                Label(L("Columns"), systemImage: "rectangle.split.3x1")
            }
            .fixedSize()
            .help(L("Configure column visibility and order"))
            .popover(isPresented: $showingColumns, arrowEdge: .bottom) { columnsPopover }
        }
    }

    /// The sort in force, as a choice of the visible columns: a stored sort on a hidden column shows as Title, as the list sorts.
    private var sortMenu: some View {
        let visible = LibraryColumn.visible(order: columnOrder, hidden: hiddenColumns)
        let effective = LibraryColumn.effectiveSort(sortColumn, ascending: sortAscending, hidden: hiddenSet)
        let choices = visible.flatMap { column in [true, false].map { LibrarySortChoice(column: column, ascending: $0) } }
        return Picker(L("Sort by"), selection: Binding(
            get: { LibrarySortChoice(column: effective.column, ascending: effective.ascending) },
            set: { sortColumn = $0.column; sortAscending = $0.ascending })) {
            ForEach(choices, id: \.self) { choice in Text(choice.label).tag(choice) }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .help(L("Sort the list by a column. Clicking a heading does the same."))
    }

    private var columnsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Configure columns")).font(.headline)
            Text(L("Drag handles or use arrows to reorder.")).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            // Title is first and fixed: its toggle is shown, but it has no handle or arrows.
            HStack(spacing: 8) {
                Color.clear.frame(width: 22, height: 1)
                Toggle(LibraryColumn.title.header, isOn: .constant(true)).disabled(true)
            }
            ForEach(Array(columns.enumerated()), id: \.element) { index, column in
                columnRow(column, index: index)
            }
            Divider()
            Button(L("Reset columns")) { columnOrder = ""; hide(Set(LibraryColumn.hiddenByDefault)) }
        }
        .buttonStyle(.borderless)
        .padding(14).frame(width: 300)
    }

    private func columnRow(_ column: LibraryColumn, index: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .padding(4).contentShape(Rectangle())
                .draggable(column.rawValue)
                .help(L("Drag to reorder"))
            Toggle(column.header, isOn: Binding(get: { !hiddenSet.contains(column) },
                                                set: { setHidden(column, !$0) }))
            Spacer(minLength: 12)
            Button { columnOrder = LibraryColumn.moved(columnOrder, column, by: -1) } label: { Image(systemName: "chevron.up") }
                .disabled(index == 0).help(L("Move up"))
            Button { columnOrder = LibraryColumn.moved(columnOrder, column, by: 1) } label: { Image(systemName: "chevron.down") }
                .disabled(index == columns.count - 1).help(L("Move down"))
        }
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { values, _ in
            guard let value = values.first, let source = LibraryColumn(rawValue: value) else { return false }
            columnOrder = LibraryColumn.moved(columnOrder, source, before: column)
            return true
        }
    }

    private func setHidden(_ column: LibraryColumn, _ hidden: Bool) {
        var set = hiddenSet
        if hidden { set.insert(column) } else { set.remove(column) }
        hide(set)
    }

    /// Sets the hidden columns. A sort on a column that ends up hidden goes back to Title in the same change,
    /// so showing that column later does not revive the sort, and the chevron and the order agree.
    private func hide(_ set: Set<LibraryColumn>) {
        hiddenColumns = set.map(\.rawValue).sorted().joined(separator: ",")
        if set.contains(sortColumn) { sortColumn = .title; sortAscending = true }
    }
}

/// The list under the library's filter bar: `items` are the grid's filtered games in the sort LibraryView
/// gives them, so filters, search and hidden games apply without a second filter here.
struct LibraryListView: View {
    let items: [LibraryItem]
    let sizes: LibrarySizes
    @Binding var sortColumn: LibraryColumn
    @Binding var sortAscending: Bool
    @Binding var columnOrder: String
    @Binding var hiddenColumns: String

    private var visibleColumns: [LibraryColumn] { LibraryColumn.visible(order: columnOrder, hidden: hiddenColumns) }
    private var effective: (column: LibraryColumn, ascending: Bool) {
        LibraryColumn.effectiveSort(sortColumn, ascending: sortAscending, hidden: LibraryColumn.hidden(in: hiddenColumns))
    }

    /// The width of the header and each row: the cells, a 12-point gap after each cell (the last one
    /// before the Play slot or the header's spacer), the 28-point slot and 12 points of padding each side.
    private var tableWidth: CGFloat {
        visibleColumns.reduce(0) { $0 + $1.width + 12 } + 28 + 24
    }

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            // Leading, not the default centre: a row narrower than the table would otherwise sit indented in the middle.
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(items) { item in
                        LibraryListRow(item: item, columns: visibleColumns, sizes: sizes)
                    }
                } header: {
                    header
                }
            }
            .frame(width: tableWidth, alignment: .leading)
        }
        .background(RoundedRectangle(cornerRadius: 9).fill(HB.card))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(HB.cardStroke))
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    /// Opaque, so the rows scrolling under it when the heading is pinned do not show through.
    private var header: some View {
        HStack(spacing: 12) {
            ForEach(visibleColumns, id: \.self) { column in
                headerCell(column)
            }
            Color.clear.frame(width: 28)   // the Play slot's place in the rows
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(HB.ground.overlay(HB.card))
        .overlay(alignment: .bottom) { Rectangle().fill(HB.cardStroke).frame(height: 1) }
    }

    /// Title is fixed, so only the other headings drag; a heading dropped on drops its column before it.
    @ViewBuilder private func headerCell(_ column: LibraryColumn) -> some View {
        if column == .title {
            heading(column)
        } else {
            heading(column)
                .draggable(column.rawValue)
                .dropDestination(for: String.self) { names, _ in
                    guard let name = names.first, let dragged = LibraryColumn(rawValue: name) else { return false }
                    columnOrder = LibraryColumn.moved(columnOrder, dragged, before: column)
                    return true
                }
        }
    }

    private func heading(_ column: LibraryColumn) -> some View {
        Button {
            // Compared with the stored column: a hidden sort falls back to Title in view only, and selecting
            // a heading makes it the stored sort too, so showing its column again does not revive the old sort.
            // One sort, the same one the chevron and the ordering use: a click on the active column flips it, any
            // other click makes that column the stored sort too, so showing its column again cannot revive an old one.
            if effective.column == column && sortColumn == column { sortAscending.toggle() } else { sortColumn = column; sortAscending = true }
        } label: {
            HStack(spacing: 3) {
                Text(column.header).lineLimit(1)
                if effective.column == column {
                    Image(systemName: effective.ascending ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                }
            }
        }
        .buttonStyle(.plain)
        .help(column == .title ? L("Sort by this column") : L("Sort by this column. Drag to move it."))
        .frame(width: column.width, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// One game in the list. A click opens its page; the hover is a faint fill behind the row, and the context
/// menu is the grid's own. The row's body reads no hover state: only LibraryRowHighlight and the Play button do.
struct LibraryListRow: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    let columns: [LibraryColumn]
    let sizes: LibrarySizes

    private var entry: GameDBEntry? { state.gameDB.entry(for: item) }
    /// The grid's rule for Play (LibraryTile.playable): anti-cheat blocks the Windows build only.
    private var playable: Bool { (state.prefersMacBuild(item) || (item.readyOnWindows && entry?.isBlocked != true)) && !state.busy }
    private var verdict: (String, Color)? { verdictLabel(entry?.status) }

    var body: some View {
        NavigationLink(value: item) {
            HStack(spacing: 12) {
                ForEach(columns, id: \.self) { column in
                    cell(column).frame(width: column.width, alignment: .leading)
                }
                LibraryRowPlay(item: item, enabled: playable)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 12).padding(.vertical, 4)   // the 42-point cover, 50 points with these: the row's height
            // The row fills the table's width, so its highlight and its divider share the header's edges.
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background { LibraryRowHighlight() }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Rectangle().fill(HB.cardStroke).frame(height: 1) }
        .contextMenu { LibraryItemMenu(item: item, playable: playable) }
    }

    @ViewBuilder private func cell(_ column: LibraryColumn) -> some View {
        switch column {
        case .title:
            HStack(spacing: 9) {
                CoverArt(item: item, thumbnail: true)
                    .frame(width: 28, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                Text(state.displayTitle(item)).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
            }
        case .store:
            SourceBadge(source: item.source, mac: state.macSteamBuild(for: item), macListed: state.macListed(item),
                        macInstalled: (item.source == .gog || item.source == .epic) && item.installedOnMac)
        case .environment:
            Text(item.bottleName ?? "—").lineLimit(1).foregroundStyle(.secondary)
        case .installed:
            Text(installedText).lineLimit(1).foregroundStyle(.secondary)
        case .lastPlayed:
            if let lastPlayed = item.lastPlayed {
                Text(lastPlayed, style: .relative).environment(\.locale, L10n.locale).lineLimit(1).foregroundStyle(.secondary)
            } else {
                Text(L("Never")).foregroundStyle(.tertiary)
            }
        case .size:
            Text(sizes.size(for: item).map { $0.formatted(.byteCount(style: .file).locale(L10n.locale)) } ?? "—")
                .lineLimit(1).foregroundStyle(.secondary)
        case .verified:
            Text(verdict?.0 ?? "—").lineLimit(1).foregroundStyle(verdict?.1 ?? Color.secondary)
        }
    }

    private var installedText: String {
        if item.needsSteamUpdate { return L("Update required") }
        if item.installed { return L("Installed") }
        if item.installedOnMac { return L("Mac version") }
        // A program whose file is gone, as on the tile (highball#269).
        return item.source == .pin ? L("File missing") : L("Not installed")
    }
}

/// The row's Play button, in a fixed 28x24 slot that holds its place whether or not the button shows, so no row
/// moves. It is always there where Play is offered, drawn quietly; it turns amber only while the pointer is on
/// the button itself. Its hover state is its own, so the row does not redraw for it. A running game shows Stop.
private struct LibraryRowPlay: View {
    @Environment(AppState.self) private var state
    let item: LibraryItem
    let enabled: Bool
    @State private var hovering = false

    var body: some View {
        // A plain frame on an empty view takes no width, so the slot is a clear rectangle with the button over it.
        Color.clear.frame(width: 28, height: 24)
            .overlay {
                if let appid = item.steamAppID, let running = state.session(forAppID: appid) {
                    circle(icon: "stop.fill", label: L("Stop")) { state.stopSession(running) }
                } else if enabled {
                    circle(icon: "play.fill", label: String(format: L("Play %@"), state.displayTitle(item))) { state.play(item) }
                }
            }
    }

    private func circle(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(hovering ? HB.amber : Color.white.opacity(0.08)).frame(width: 24, height: 24)
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(hovering ? Color(red: 0.13, green: 0.08, blue: 0.01) : Color.secondary)
                    .offset(x: icon == "play.fill" ? 1 : 0)
            }
        }
        .buttonStyle(.plain)
        .onContinuousHover { phase in
            switch phase {
            case .active: if !hovering { hovering = true }
            case .ended: hovering = false
            }
        }
        .accessibilityLabel(label)
    }
}

/// The row's hover fill, as the prototype draws it: a faint rounded card behind the row, on its own so only
/// this fill redraws when the pointer moves. Continuous hover, as on the tile (see LibraryTile), because a plain
/// onHover misses the exit when the list scrolls under a still pointer.
private struct LibraryRowHighlight: View {
    @State private var hovering = false

    var body: some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(hovering ? HB.card : Color.clear)
            .onContinuousHover { phase in
                switch phase {
                case .active: if !hovering { hovering = true }
                case .ended: hovering = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                hovering = false
            }
    }
}
