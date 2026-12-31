internal import Algorithms
public import Color
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GridPickerMetrics: Hashable, Sendable {
    public var spacing: CGFloat? = nil
    public var padding: CGFloat? = nil
    public var corners: CornerRadii.Tier = .control
    public var selectedColor: SolvedColorScheme.Role = .selected
    public var hoveredColor: SolvedColorScheme.Role = .hover
    public var pressedColor: SolvedColorScheme.Role = .pressed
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
            }.focusable(slots.offered.first != nil).focused($isFocused).focusEffectDisabled().onRovingMoveCommand { delta in
                slots.step(delta, from: selection).map { id in $selection.commit(id) } != nil
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }

    private func cell(_ tile: Subview, isSelected: Bool) -> some View {
        let (id, explain) = (tile.containerValues.tag(for: ID.self), tile.containerValues.unavailableOption)
        return Button {
            switch (explain, id) {
            case (let explain?, _): explain()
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

    var offered: some BidirectionalCollection<ID> { slots.lazy.compactMap { slot in slot.isLocked ? nil : slot.id } }

    func index(of id: ID) -> Int? { slots.firstIndex { $0.id == id && !$0.isLocked } ?? slots.firstIndex { $0.id == id } }

    func step(_ delta: RovingDelta, from id: ID) -> ID? {
        let path = sequence(state: index(of: id)) { place -> Int? in
            let next = RovingFocus.step2D(in: slots.indices, columns: columns, current: place, delta: delta).flatMap { next in next == place ? nil : next }
            place = next ?? place
            return next
        }
        return switch delta {
        case .home: offered.first
        case .end: offered.last
        case .up, .down, .left, .right, .pageUp, .pageDown:
            path.prefix(slots.count).first { place in !slots[place].isLocked && slots[place].id != nil && slots[place].id != id }.flatMap { place in slots[place].id }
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
        let wash = isSelected ? metrics.selectedColor : configuration.isPressed ? metrics.pressedColor : isHovered ? metrics.hoveredColor : nil
        configuration.label.padding(metrics.padding ?? theme.spacing.xs).frame(maxWidth: .infinity, maxHeight: .infinity).background { wash.map { role in shape.fill(.theme(role)) } }.contentShape(
            [.interaction, .focusEffect], shape
        ).selectionCue(isSelected, in: shape, prominence: .always).onHoverIntent { isHovered = $0 }.motionAnimation(.micro, value: wash)
    }
}

private struct UnavailableOptionKey: ContainerValueKey { static var defaultValue: (@MainActor () -> Void)? { nil } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues {
    var unavailableOption: (@MainActor () -> Void)? {
        get { self[UnavailableOptionKey.self] }
        set { self[UnavailableOptionKey.self] = newValue }
    }
}

extension View { public func unavailableOption(_ explain: @escaping @MainActor () -> Void) -> some View { containerValue(\.unavailableOption, explain) } }
