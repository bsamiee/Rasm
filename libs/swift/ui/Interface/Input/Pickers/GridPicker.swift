internal import Algorithms
public import Color
public import CoreFoundation
public import Desktop
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GridPickerMetrics: Hashable, Sendable {
    public var spacing: CGFloat? = nil
    public var padding: CGFloat? = nil
    public var pageSize: Int? = nil
    public var tileSize: CGFloat? = nil
    public var corners: CornerRadii.Tier = .control
    public var fill: StateValue<SolvedColorScheme.Role?> = StateValue(nil, [.hovered: .hover, .pressed: .pressed, .selected: .selected])

    func fits(_ dimensions: SIMD2<Int>, within width: CGFloat, tile: CGFloat, spacing gap: CGFloat) -> Bool {
        let count = CGFloat(max(dimensions.x, dimensions.y))
        let side = tile + 2 * (padding ?? gap)
        let step = spacing ?? gap
        return side > 0 && step >= 0 && width.isFinite && count * side + (count - 1) * step <= width
    }
}

public struct GridSpanPicker: View {
    @Binding private var selection: GridCell
    @Environment(\.theme) private var theme
    @State private var width: CGFloat = 0

    public init(selection: Binding<GridCell>) { _selection = selection }

    public var body: some View {
        let tile = theme.gridPicker.tileSize?.positiveFinite ?? theme.spacing.lg
        VStack(spacing: theme.spacing.sm) {
            pair($selection.dimensions, through: .init(repeating: .max), Text("Columns \(selection.columns)", bundle: .module), Text("Rows \(selection.rows)", bundle: .module))
            if theme.gridPicker.fits(selection.dimensions, within: width, tile: tile, spacing: theme.spacing.xs) {
                GridPicker(LocalizedStringResource("Grid cell", bundle: .module), selection: .init($selection.origin), columns: selection.columns) {
                    ForEach(0..<selection.rows, id: \.self) { row in
                        ForEach(0..<selection.columns, id: \.self) { column in
                            let point = SIMD2(column, row)
                            Rectangle().fill(.theme(selection.contains(point) ? .highlight : .hover)).frame(minWidth: tile, minHeight: tile).accessibilityLabel(
                                Text("Row \(row + 1), column \(column + 1)", bundle: .module)
                            ).tag(point)
                        }
                    }
                }
            } else {
                pair(
                    $selection.origin, from: 0, through: selection.dimensions &- .init(repeating: 1), Text("Column \(selection.column + 1)", bundle: .module),
                    Text("Row \(selection.row + 1)", bundle: .module))
            }
            pair($selection.span, through: selection.maximumSpan, Text("Column span \(selection.columnSpan)", bundle: .module), Text("Row span \(selection.rowSpan)", bundle: .module))
        }.frame(maxWidth: .infinity).onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }

    private func pair(_ value: Binding<SIMD2<Int>>, from lower: Int = 1, through maximum: SIMD2<Int>, _ column: Text, _ row: Text) -> some View {
        HStack {
            Stepper(value: value.x, in: lower...maximum.x) { column }
            Stepper(value: value.y, in: lower...maximum.y) { row }
        }
    }
}

public struct GridPicker<ID: Hashable, Tiles: View>: View {
    private let title: LocalizedStringResource

    private let selection: OptionSelection<ID>
    @State private var cursor: ID?

    private let columns: Int
    private let tiles: Tiles

    @Environment(\.theme) private var theme

    @FocusState private var isFocused: Bool

    public init(_ title: LocalizedStringResource, selection: OptionSelection<ID>, columns: Int, @ContentBuilder tiles: () -> Tiles) {
        (self.title, self.selection, self.columns, self.tiles) = (title, selection, max(1, columns), tiles())
    }

    public var body: some View {
        let spacing = theme.gridPicker.spacing ?? theme.spacing.xs
        Group(subviews: tiles) { tiles in
            let slots = GridSlots(tiles.map { tile in (tile.containerValues.tag(for: ID.self), tile.containerValues.unavailableOption != nil) }, columns: columns)
            let selected = selection.ids
            let marked = Set(selected.compactMap(slots.index))
            let focus = cursor.flatMap { slots.offered.contains($0) ? $0 : nil } ?? slots.offered.first(where: selected.contains)
            let focused = focus.flatMap(slots.index)
            Grid(horizontalSpacing: spacing, verticalSpacing: spacing) {
                ForEach(tiles.enumerated().chunks(ofCount: columns), id: \.first?.offset) { row in
                    GridRow { ForEach(row, id: \.offset) { index, tile in cell(tile, isSelected: marked.contains(index), focused: index == focused) } }
                }
            }.focusable(slots.offered.first != nil, interactions: .activate).focused($isFocused).focusEffectDisabled().onRovingMoveCommand(pageSize: theme.gridPicker.pageSize) { delta in
                let next = slots.step(delta, from: focus)
                cursor = next ?? focus
                selection.choose(selection.allowsSeveral ? nil : next)
                return next != nil
            }.onFieldKey([.return, .space], phases: .down) { key in selection.toggle(key.heldModifiers.isEmpty && isFocused ? focus : nil) }.onChange(of: isFocused) { _, focused in
                cursor = focused ? focus ?? slots.offered.first : nil
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }

    private func cell(_ tile: Subview, isSelected: Bool, focused: Bool) -> some View {
        let (id, explain) = (tile.containerValues.tag(for: ID.self), tile.containerValues.unavailableOption)
        let action: (@MainActor () -> Void)? = id.flatMap { id in
            explain?.value
                ?? (selection.canSelect(id)
                    ? { @MainActor in
                        cursor = id
                        selection.toggle(id)
                    } : nil)
        }
        return Button {
            action?()
        } label: {
            tile.opacity(explain == nil ? 1 : theme.controls.disabledOpacity)
        }.buttonStyle(TileButtonStyle(isSelected: isSelected)).focusable(false).focusVisibleRing(isFocused: isFocused && focused, tier: theme.gridPicker.corners).disabled(action == nil)
            .accessibilityValue(Text(.unavailable), isEnabled: explain != nil)
    }
}

struct GridSlots<ID: Hashable> {
    private let slots: [(id: ID?, isLocked: Bool)]
    private let columns: Int

    init(_ slots: [(id: ID?, isLocked: Bool)], columns: Int) { (self.slots, self.columns) = (slots, columns) }

    private func option(at index: Int) -> ID? { slots[index].isLocked ? nil : slots[index].id }

    var offered: some BidirectionalCollection<ID> { slots.indices.lazy.compactMap(option(at:)) }

    func index(of id: ID) -> Int? { slots.indices.first { option(at: $0) == id } ?? slots.firstIndex { $0.id == id } }

    func step(_ delta: RovingDelta, from id: ID?) -> ID? {
        func advance(_ place: Int?) -> Int? { RovingFocus.step2D(in: slots.indices, columns: columns, current: place, delta: delta).flatMap { $0 == place ? nil : $0 } }
        switch (delta.move, id.flatMap(index)) {
        case (.boundary(let end), _): return end ? offered.last : offered.first
        case (.step(_, let distance, _), nil): return distance < 0 ? offered.last : offered.first
        case (.step, let current?): return advance(current).flatMap { start in sequence(first: start) { advance($0) }.prefix(slots.count).lazy.compactMap(option(at:)).first { $0 != id } }
        }
    }
}

private struct TileButtonStyle: ButtonStyle {
    let isSelected: Bool

    @Environment(\.theme) private var theme

    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let metrics = theme.gridPicker
        let shape = theme.surfaceShape(metrics.corners)
        let state = ControlState(isEnabled: isEnabled, isHovered: isHovered, isPressed: configuration.isPressed, selection: isSelected ? .selected : .unselected)
        let wash = metrics.fill[state]
        configuration.label.padding(metrics.padding ?? theme.spacing.xs).frame(maxWidth: .infinity, maxHeight: .infinity).background { wash.map { role in shape.fill(.theme(role)) } }.contentShape(
            [.interaction, .focusEffect], shape
        ).selectionCue(isSelected, in: shape, prominence: .always).onHoverIntent { isHovered = $0 }.motionAnimation(.micro, value: wash)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry var unavailableOption: Reference<@MainActor () -> Void>? }

extension View { public func unavailableOption(_ explain: @escaping @MainActor () -> Void) -> some View { containerValue(\.unavailableOption, Reference(explain)) } }
