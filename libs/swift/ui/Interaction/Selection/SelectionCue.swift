internal import Appearance
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SelectionCueProminence: Equatable, Hashable, Sendable {
    case automatic
    case always
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func selectionCue<S: InsettableShape>(
        _ isSelected: Bool,
        in shape: S,
        prominence: SelectionCueProminence = .automatic,
    ) -> some View {
        modifier(InsettableSelectionCueModifier(isSelected: isSelected, shape: shape, prominence: prominence))
    }

    public func selectionCue<S: Shape>(
        _ isSelected: Bool,
        in shape: S,
        prominence: SelectionCueProminence = .automatic,
    ) -> some View {
        modifier(ShapeSelectionCueModifier(isSelected: isSelected, shape: shape, prominence: prominence))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct InsettableSelectionCueModifier<Outline: InsettableShape>: ViewModifier {
    let isSelected: Bool
    let shape: Outline
    let prominence: SelectionCueProminence

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let showsCue = isSelected && (prominence == .always || differentiateWithoutColor)
        content
            .overlay {
                if showsCue {
                    shape.strokeBorder(theme.colors.accent, lineWidth: max(2, 2 * pixelLength))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ShapeSelectionCueModifier<Outline: Shape>: ViewModifier {
    let isSelected: Bool
    let shape: Outline
    let prominence: SelectionCueProminence

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let showsCue = isSelected && (prominence == .always || differentiateWithoutColor)
        content
            .overlay {
                if showsCue {
                    shape.stroke(theme.colors.accent, lineWidth: max(2, 2 * pixelLength))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
