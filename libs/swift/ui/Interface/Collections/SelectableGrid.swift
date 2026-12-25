internal import Algorithms
internal import AppKit
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GridMetrics: Codable, Hashable, Sendable {
    public var minimumCellWidth: CGFloat = 96
    public var aspectRatio: CGFloat = 1
    public var spacing: CGFloat = 12
}

struct GridArrangement: Equatable {
    let columns: Int
    let cell: CGSize
    let spacing: CGFloat
    let width: CGFloat

    init(width: CGFloat, metrics: GridMetrics) {
        let spacing = max(0, metrics.spacing)
        let count = ((width + spacing) / max(1, metrics.minimumCellWidth + spacing)).rounded(.down)
        columns = max(1, Int(exactly: count) ?? 1)
        let length = max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        cell = CGSize(width: length, height: length / (metrics.aspectRatio > 0 ? metrics.aspectRatio : 1))
        self.spacing = spacing
        self.width = width
    }

    func frame(at index: Int, layoutDirection: LayoutDirection) -> CGRect {
        let (row, column) = index.quotientAndRemainder(dividingBy: columns)
        let leading = CGFloat(column) * (cell.width + spacing)
        return CGRect(origin: CGPoint(x: layoutDirection == .leftToRight ? leading : width - leading - cell.width, y: CGFloat(row) * (cell.height + spacing)), size: cell)
    }
}

public struct SelectableGrid<Item: Identifiable, Cell: View>: View where Item.ID: Sendable {
    private let items: [Item]
    private let count: ClosedRange<Int>
    private let open: ((Set<Item.ID>) -> Void)?
    private let cell: (Item, Bool) -> Cell
    @Binding private var selection: Set<Item.ID>

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var isFocused: Bool
    @State private var width: CGFloat = 0
    @State private var visibleRows = 1
    @State private var anchor: Item.ID?
    @State private var highlighted: Item.ID?
    @State private var position = ScrollPosition(idType: Item.ID.self)

    public init(
        _ items: some RandomAccessCollection<Item>, selection: Binding<Set<Item.ID>>, count: ClosedRange<Int> = 0...Int.max, open: ((Set<Item.ID>) -> Void)? = nil,
        @ContentBuilder cell: @escaping (Item, _ isSelected: Bool) -> Cell
    ) {
        self.items = items.uniqued(on: \.id)
        self.count = count
        self.open = open
        self.cell = cell
        _selection = selection
    }

    public init(_ items: some RandomAccessCollection<Item>, selection: Binding<Item.ID?>, open: ((Set<Item.ID>) -> Void)? = nil, @ContentBuilder cell: @escaping (Item, _ isSelected: Bool) -> Cell) {
        self.init(
            items, selection: Binding(get: { Set(selection.wrappedValue.map { [$0] } ?? []) }, set: { ids, transaction in selection.transaction(transaction).wrappedValue = ids.first }), count: 0...1,
            open: open, cell: cell)
    }

    public var body: some View {
        let grid = theme.grid
        let columns = GridArrangement(width: width, metrics: grid).columns
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: grid.spacing), count: columns), spacing: grid.spacing) { ForEach(items) { item in tile(item) } }.scrollTargetLayout()
                .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }.contentShape(.rect).marqueeSelection(
                    selection: Binding(get: { selection }, set: { ids in change { $0.replace(with: ids) } }), itemFrames: frames, isEnabled: count.upperBound > 1,
                    shouldBegin: { point in !frames().contains { $0.frame.contains(point) } })
        }.concentricScrollIndicators().scrollBounceBehavior(.basedOnSize).scrollPosition($position).onScrollTargetVisibilityChange(idType: Item.ID.self) { ids in
            visibleRows = max(1, ids.count / columns)
        }.focusable(isEnabled && !items.isEmpty).focused($isFocused).focusEffectDisabled().onKeyPress(keys: RovingDelta.keys, phases: [.down, .repeat]) { press in navigate(press, columns: columns) }
            .onKeyPress(keys: [.return], phases: .down) { press in
                switch (press.heldModifiers.isEmpty && !selection.isEmpty, open) {
                case (true, let open?):
                    open(selection)
                    return .handled
                case (_, _): return .ignored
                }
            }.onCommand(#selector(NSResponder.selectAll(_:)), perform: count.upperBound > 1 ? { change { $0.selectAll(in: items.map(\.id)) } } : nil).onChange(of: items.map(\.id)) { _, ids in
                change { $0.keep(only: ids) }
            }.onAppear(perform: reveal).offersReload().accessibilityElement(children: .contain)
    }

    private func tile(_ item: Item) -> some View {
        let isSelected = selection.contains(item.id)
        return cell(item, isSelected).frame(maxWidth: .infinity, maxHeight: .infinity).aspectRatio(theme.grid.aspectRatio, contentMode: .fit).contentShape(.rect).selectionCue(
            isSelected, in: theme.surfaceShape(.control)
        ).focusVisibleRing(isFocused: isFocused && highlighted == item.id).onTapGesture { choose(item.id, modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags)) }.simultaneousGesture(
            TapGesture(count: 2).onEnded { open?(selection) }
        ).allowsWindowActivationEvents().accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityAction {
            choose(item.id, modifiers: count.upperBound > 1 ? .command : [])
        }.id(item.id)
    }

    // --- [SELECTION]

    private func frames() -> [(id: Item.ID, frame: CGRect)] {
        let arrangement = GridArrangement(width: width, metrics: theme.grid)
        return items.enumerated().map { index, item in (item.id, arrangement.frame(at: index, layoutDirection: layoutDirection)) }
    }

    private func change(_ edit: (inout SelectionModel<Item.ID>) -> Void) {
        var model = SelectionModel(selection, anchor: anchor, focus: highlighted, count: count)
        edit(&model)
        (anchor, highlighted) = (model.anchor, model.focus)
        $selection.commit(model.ids)
    }

    private func reveal() {
        switch selection.first {
        case let id?: position.scrollTo(id: id, anchor: .center)
        case nil: ()
        }
    }

    private func choose(_ id: Item.ID, modifiers: EventModifiers) {
        isFocused = true
        change { $0.select(id, in: items.map(\.id), modifiers: modifiers) }
    }

    private func navigate(_ press: KeyPress, columns: Int) -> KeyPress.Result {
        let held = press.heldModifiers
        let delta = held.isSubset(of: .shift) ? RovingDelta.movement(for: press.key, axes: [.horizontal, .vertical], layoutDirection: layoutDirection, pageSize: visibleRows) : nil
        let next = delta.flatMap { delta in RovingFocus.step2D(in: items.map(\.id).chunks(ofCount: columns).map(Array.init), current: highlighted ?? selection.first, delta: delta) }
        switch next {
        case let id?:
            choose(id, modifiers: held)
            position.scrollTo(id: id)
            return .handled
        case nil: return .ignored
        }
    }
}
