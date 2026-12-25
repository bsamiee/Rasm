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
            let rows = Array(tiles.chunks(ofCount: columns))
            let ids = rows.map { row in row.compactMap { tile in tile.containerValues.tag(for: ID.self) } }
            let locked = Set(tiles.compactMap { tile in tile.containerValues.unavailableOption.flatMap { _ in tile.containerValues.tag(for: ID.self) } })
            Grid(horizontalSpacing: spacing, verticalSpacing: spacing) { ForEach(rows.enumerated(), id: \.offset) { _, row in GridRow { ForEach(row) { tile in cell(tile) } } } }.focusable(
                !ids.joined().allSatisfy(locked.contains)
            ).focused($isFocused).focusEffectDisabled().onRovingMoveCommand { delta in
                RovingFocus.step2D(in: ids, current: selection, delta: delta, skipping: locked).map { id in $selection.commit(id) } != nil
            }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }

    private func cell(_ tile: Subview) -> some View {
        let (id, explain) = (tile.containerValues.tag(for: ID.self), tile.containerValues.unavailableOption)
        let isSelected = id == selection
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

// --- [OPERATIONS] ----------------------------------------------------------------------

private struct UnavailableOptionKey: ContainerValueKey { static var defaultValue: (@MainActor () -> Void)? { nil } }

extension ContainerValues {
    var unavailableOption: (@MainActor () -> Void)? {
        get { self[UnavailableOptionKey.self] }
        set { self[UnavailableOptionKey.self] = newValue }
    }
}

extension View { public func unavailableOption(_ explain: @escaping @MainActor () -> Void) -> some View { containerValue(\.unavailableOption, explain) } }

extension RovingFocus {
    static func step2D<ID: Hashable>(in rows: [[ID]], current: ID, delta: RovingDelta, skipping locked: Set<ID>) -> ID? {
        let offered = rows.joined().filter { id in !locked.contains(id) }
        return switch delta {
        case .home: offered.first
        case .end: offered.last
        case .up, .down, .left, .right, .pageUp, .pageDown:
            sequence(first: current) { origin in step2D(in: rows, current: origin, delta: delta).flatMap { next in next == origin ? nil : next } }.dropFirst().prefix(rows.joined().count).first { id in
                !locked.contains(id)
            }
        }
    }
}
