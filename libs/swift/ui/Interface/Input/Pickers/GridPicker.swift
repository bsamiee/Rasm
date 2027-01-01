internal import Algorithms
public import Color
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GridPickerMetrics: Hashable, Sendable {
    public var spacing: CGFloat? = nil
    public var padding: CGFloat? = nil
    public var pageSize: Int? = nil
    public var corners: CornerRadii.Tier = .control
    public var fill: StateValue<SolvedColorScheme.Role?> = StateValue(nil, [.hovered: .hover, .pressed: .pressed, .selected: .selected])
}

public struct GridPicker<ID: Hashable, Tiles: View>: View {
    private let title: LocalizedStringResource

    @Binding private var selection: ID

    private let columns: Int
    private let tiles: Tiles

    @Environment(\.theme) private var theme

    @FocusState private var isFocused: Bool

    public init(_ title: LocalizedStringResource, selection: Binding<ID>, columns: Int, @ContentBuilder tiles: () -> Tiles) {
        (self.title, _selection, self.columns, self.tiles) = (title, selection, max(1, columns), tiles())
    }

    public var body: some View {
        let spacing = theme.gridPicker.spacing ?? theme.spacing.xs
        Group(subviews: tiles) { tiles in
            let slots = GridSlots(tiles.map { tile in (tile.containerValues.tag(for: ID.self), tile.containerValues.unavailableOption != nil) }, columns: columns)
            let marked = slots.index(of: selection)
            Grid(horizontalSpacing: spacing, verticalSpacing: spacing) {
                ForEach(tiles.enumerated().chunks(ofCount: columns), id: \.first?.offset) { row in GridRow { ForEach(row, id: \.offset) { index, tile in cell(tile, isSelected: index == marked) } } }
            }.focusable(slots.offered.first != nil, interactions: .activate).focused($isFocused).focusEffectDisabled().onRovingMoveCommand(pageSize: theme.gridPicker.pageSize) { delta in
                slots.step(delta, from: selection).map { id in $selection.commit(id) } != nil
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }

    private func cell(_ tile: Subview, isSelected: Bool) -> some View {
        let (id, explain) = (tile.containerValues.tag(for: ID.self), tile.containerValues.unavailableOption)
        return Button {
            switch (explain, id) {
            case (let explain?, _): explain.value()
            case (nil, let id?): $selection.commit(id)
            case (nil, nil): ()
            }
        } label: {
            tile.opacity(explain == nil ? 1 : theme.controls.disabledOpacity)
        }.buttonStyle(TileButtonStyle(isSelected: isSelected)).focusable(false).focusVisibleRing(isFocused: isFocused && isSelected, tier: theme.gridPicker.corners).disabled(id == nil)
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

    func step(_ delta: RovingDelta, from id: ID) -> ID? {
        func advance(_ place: Int?) -> Int? { RovingFocus.step2D(in: slots.indices, columns: columns, current: place, delta: delta).flatMap { $0 == place ? nil : $0 } }
        return switch delta {
        case .home: offered.first
        case .end: offered.last
        case .up, .down, .left, .right, .pageUp, .pageDown:
            advance(index(of: id)).flatMap { start in sequence(first: start) { advance($0) }.prefix(slots.count).lazy.compactMap(option(at:)).first { $0 != id } }
        }
    }
}

private struct TileButtonStyle: ButtonStyle {
    let isSelected: Bool

    @Environment(\.theme) private var theme

    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let metrics = theme.gridPicker
        let shape = theme.surfaceShape(metrics.corners)
        let state: ControlState = [isSelected ? .selected : [], configuration.isPressed ? .pressed : [], isHovered ? .hovered : []]
        let wash = metrics.fill[state]
        configuration.label.padding(metrics.padding ?? theme.spacing.xs).frame(maxWidth: .infinity, maxHeight: .infinity).background { wash.map { role in shape.fill(.theme(role)) } }.contentShape(
            [.interaction, .focusEffect], shape
        ).selectionCue(isSelected, in: shape, prominence: .always).onHoverIntent { isHovered = $0 }.motionAnimation(.micro, value: wash)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry var unavailableOption: Reference<@MainActor () -> Void>? }

extension View { public func unavailableOption(_ explain: @escaping @MainActor () -> Void) -> some View { containerValue(\.unavailableOption, Reference(explain)) } }
