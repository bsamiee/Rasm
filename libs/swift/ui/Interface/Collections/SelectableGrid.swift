internal import Algorithms
internal import AppKit
internal import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GridMetrics: Codable, Hashable, Sendable {
    public var minimumCellWidth: CGFloat = 96
    public var aspectRatio: CGFloat = 1
    public var spacing: CGFloat = 12
    public var marqueeDistance: CGFloat = 3
}

struct GridArrangement: Equatable {
    let columns: Int
    let cell: CGSize
    let spacing: CGFloat
    let aspectRatio: CGFloat
    private let width: CGFloat
    private let direction: LayoutDirection

    init(width: CGFloat, metrics: GridMetrics, layoutDirection direction: LayoutDirection = .leftToRight) {
        let width = width.nonnegativeFinite ?? 0
        spacing = metrics.spacing.nonnegativeFinite ?? 0
        aspectRatio = metrics.aspectRatio.positiveFinite ?? 1
        let count = ((width + spacing) / max(1, (metrics.minimumCellWidth.positiveFinite ?? GridMetrics().minimumCellWidth) + spacing)).rounded(.down)
        columns = max(1, Int(exactly: count) ?? 1)
        let length = max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        cell = CGSize(width: length, height: length / aspectRatio)
        (self.width, self.direction) = (width, direction)
    }

    func frame(at index: Int) -> CGRect {
        let (row, column) = index.quotientAndRemainder(dividingBy: columns)
        let leading = CGFloat(column) * (cell.width + spacing)
        return CGRect(origin: CGPoint(x: direction == .leftToRight ? leading : width - leading - cell.width, y: CGFloat(row) * (cell.height + spacing)), size: cell)
    }

    func indices(meeting bounds: CGRect, in items: Range<Int>) -> [Int] {
        func indices(_ first: CGFloat, _ last: CGFloat, stride: CGFloat, limit: Int) -> Range<Int> {
            func offset(_ value: CGFloat) -> Int { min(limit, Int(exactly: (max(0, value) / stride).rounded(.down)) ?? limit) }
            let lower = offset(first)
            return lower..<max(lower, min(limit - 1, offset(last)) + 1)
        }
        let rows = indices(bounds.minY, bounds.maxY, stride: cell.height + spacing, limit: 1 + (items.upperBound - 1) / columns)
        let right = width - bounds.maxX
        let (first, last) = direction == .leftToRight ? (bounds.minX, bounds.maxX) : (bounds.size == .zero ? right.nextDown : right, width - bounds.minX)
        let across = indices(first, last, stride: cell.width + spacing, limit: min(items.upperBound, columns))
        return product(rows, across).compactMap { row, column in
            let index = row * columns + column
            let tile = frame(at: index)
            return items.contains(index) && (bounds.size == .zero ? tile.contains(bounds.origin) : tile.intersects(bounds)) ? index : nil
        }
    }
}

public struct SelectableGrid<Item: Identifiable, Cell: View>: View where Item.ID: Sendable {
    private struct Layout: Equatable {
        let arrangement: GridArrangement
        let ids: OrderedSet<Item.ID>
    }

    private let items: IdentifiedArrayOf<Item>
    private let count: ClosedRange<Int>
    private let onOpen: ((Set<Item.ID>) -> Void)?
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
        self.items = IdentifiedArray(items, uniquingIDsWith: { first, _ in first })
        self.count = count
        onOpen = open
        self.cell = cell
        _selection = selection
    }

    public init(
        _ items: some RandomAccessCollection<Item>, selection: Binding<Item.ID?>, allowsEmptySelection: Bool = true, open: ((Set<Item.ID>) -> Void)? = nil,
        @ContentBuilder cell: @escaping (Item, _ isSelected: Bool) -> Cell
    ) {
        let single = Binding<Set<Item.ID>>(
            get: { selection.wrappedValue.map { [$0] } ?? [] },
            set: { ids, transaction in selection.transaction(transaction).commit(ids.first ?? (allowsEmptySelection ? nil : selection.wrappedValue)) })
        self.init(items, selection: single, count: 0...1, open: open, cell: cell)
    }

    private var model: Binding<SelectionModel<Item.ID>> { $selection.model(in: items.ids, anchor: $anchor, focus: $highlighted, count: count) }
    private var canChoose: Bool { isEnabled && count.upperBound > 0 }

    public var body: some View {
        let arrangement = GridArrangement(width: width, metrics: theme.grid, layoutDirection: layoutDirection)
        let (ids, chosen) = (items.ids, model.wrappedValue)
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: arrangement.spacing), count: arrangement.columns), spacing: arrangement.spacing) {
                ForEach(items) { item in tile(item, among: chosen, aspectRatio: arrangement.aspectRatio) }
            }.scrollTargetLayout().onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }.contentShape(.rect).modifier(
                MarqueeSelection(
                    selection: Binding(get: { model.wrappedValue.ids }, set: { marked in model.wrappedValue.replace(with: ids.lazy.filter(marked.contains)) }),
                    source: .intersections { bounds in Set(arrangement.indices(meeting: bounds, in: ids.indices).map { ids[$0] }) }, coordinateSpace: .local,
                    minimumDistance: theme.grid.marqueeDistance, isEnabled: count.upperBound > 1,
                    shouldBegin: { contact in arrangement.indices(meeting: CGRect(origin: contact.start, size: .zero), in: ids.indices).isEmpty }, layout: Layout(arrangement: arrangement, ids: ids)))
        }.concentricScrollIndicators().scrollBounceBehavior(.basedOnSize).scrollPosition($position).onScrollTargetVisibilityChange(idType: Item.ID.self) { visible in
            visibleRows = max(1, Set(visible.compactMap { id in ids.firstIndex(of: id).map { $0 / arrangement.columns } }).count)
        }.focusable(canChoose && !ids.isEmpty).focused($isFocused).focusEffectDisabled().onFieldKey(RovingDelta.keys) { press in navigate(press, columns: arrangement.columns) }.onFieldKey(
            [.return], phases: .down
        ) { press in press.heldModifiers.isEmpty && open() }.onCommand(
            #selector(NSResponder.selectAll(_:)), perform: isEnabled && count.upperBound > 1 ? { model.wrappedValue.selectAll(in: ids) } : nil
        ).onChange(of: [selection, chosen.ids], initial: true) { $selection.commit(chosen.ids) }.onAppear { position = chosen.anchor.map { id in ScrollPosition(id: id, anchor: .center) } ?? position }
            .offersReload().accessibilityElement(children: .contain)
    }

    private func tile(_ item: Item, among chosen: SelectionModel<Item.ID>, aspectRatio: CGFloat) -> some View {
        let isSelected = chosen.ids.contains(item.id)
        let select = canChoose ? choose : nil
        return cell(item, isSelected).frame(maxWidth: .infinity, maxHeight: .infinity).aspectRatio(aspectRatio, contentMode: .fit).contentShape(.rect).accessibilityElement(children: .combine)
            .selectionCue(isSelected, in: theme.surfaceShape(.control)).focusVisibleRing(isFocused: isFocused && chosen.focus == item.id).onPrimaryClick(of: item.id) { modifiers, clicks in
                switch clicks {
                case 1: select?(item.id, modifiers)
                case 2: open(including: item.id)
                default: ()
                }
            }.allowsWindowActivationEvents().accessibilityAddTraits(canChoose ? .isButton : []).accessibilityAction { select?(item.id, count.upperBound > 1 ? .command : []) }.accessibilityActions {
                isSelected && onOpen != nil ? Button(LocalizedStringResource.open) { open(including: item.id) } : nil
            }.id(item.id)
    }

    @discardableResult private func open(including id: Item.ID? = nil) -> Bool {
        let chosen = model.wrappedValue.ids.intersection(selection)
        switch onOpen {
        case let open? where isEnabled && !chosen.isEmpty && id.map(chosen.contains) != false:
            open(chosen)
            return true
        case .some, nil: return false
        }
    }

    private func choose(_ id: Item.ID, modifiers: EventModifiers) {
        isFocused = true
        model.wrappedValue.select(id, in: items.ids, modifiers: modifiers)
    }

    private func navigate(_ press: KeyPress, columns: Int) -> Bool {
        let (ids, held, chosen) = (items.ids, press.heldModifiers, model.wrappedValue)
        let delta = canChoose && held.isSubset(of: .shift) ? RovingDelta.movement(for: press.key, axes: [.horizontal, .vertical], layoutDirection: layoutDirection, pageSize: visibleRows) : nil
        let current = (chosen.focus ?? chosen.anchor).flatMap(ids.firstIndex(of:))
        return delta.flatMap { delta in RovingFocus.step2D(in: ids.indices, columns: columns, current: current, delta: delta) }.map { index in
            choose(ids[index], modifiers: held)
            let accepted = highlighted == ids[index]
            position = accepted ? ScrollPosition(id: ids[index]) : position
            return accepted
        } ?? false
    }
}
