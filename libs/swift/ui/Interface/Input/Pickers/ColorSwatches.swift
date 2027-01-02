private import CasePathsCore
public import Color
internal import ColorUI
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct ColorSwatch: Equatable, Sendable {
    @Init(label: "_") public var color: PerceptualColor
    public var weight: Double?
    public var label: LocalizedStringResource?
}

public struct ColorSwatchBar: View {
    private let swatches: [ColorSwatch]
    private let selection: PerceptualColor?
    private let showsWeights: Bool
    private let onSelect: ((ColorSwatch) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    public init(_ swatches: [ColorSwatch], selection: PerceptualColor? = nil, showsWeights: Bool = false, onSelect: ((ColorSwatch) -> Void)? = nil) {
        (self.swatches, self.selection, self.showsWeights, self.onSelect) = (swatches, selection, showsWeights, onSelect)
    }

    public var body: some View {
        FlowLayout(spacing: theme.spacing.xs) {
            ForEach(swatches.enumerated(), id: \.offset) { _, swatch in
                Group {
                    switch onSelect {
                    case let onSelect?:
                        Button {
                            onSelect(swatch)
                        } label: {
                            tile(swatch)
                        }.buttonStyle(.plain).contentShape(.focusEffect, theme.surfaceShape(theme.colorEditor.controlCorners))
                    case nil: tile(swatch).focusable(isEnabled, interactions: .edit)
                    }
                }.copyable([swatch.color.swiftUIColor])
            }
        }
    }

    private func tile(_ swatch: ColorSwatch) -> some View {
        let style: (border: SolvedColorScheme.Role, width: CGFloat, checkOpacity: Double, traits: AccessibilityTraits) =
            selection == swatch.color ? (.accent, theme.colorEditor.selectedBorder, 1, .isSelected) : (.borderSubtle, 1, 0, [])
        let name = swatch.label.map { Text($0) } ?? Text("\(accessibilityName: swatch.color.swiftUIColor)")
        let weight = swatch.weight.map { Text($0, format: .percent.precision(.fractionLength(0))) }
        return VStack(spacing: theme.spacing.xs) {
            ColorChip(color: swatch.color).hairlineBorder(.theme(style.border), in: theme.surfaceShape(theme.colorEditor.controlCorners), widthMultiplier: style.width).overlay {
                Image(systemName: theme.symbols.selected.name).font(theme.typography.caption2.weight(.bold)).foregroundStyle(
                    (swatch.color.prefersLightForeground ? PerceptualColor.white : .black).swiftUIColor
                ).opacity(style.checkOpacity).accessibilityHidden(true)
            }
            showsWeights ? weight?.font(theme.typography.caption2.monospacedDigit()).foregroundStyle(.theme(.secondary)) : nil
        }.draggable(swatch.color.swiftUIColor).help(Text(verbatim: swatch.color.formatted(.hex))).accessibilityElement(children: .ignore).accessibilityLabel(name).accessibilityValue(
            weight ?? Text(verbatim: "")
        ).accessibilityAddTraits(style.traits)
    }
}

struct ColorChip: View {
    let color: PerceptualColor

    @Environment(\.theme) private var theme

    var body: some View {
        let size = theme.colorEditor.swatchSize
        ColorCheckerboard().overlay(color.swiftUIColor).clipShape(theme.surfaceShape(theme.colorEditor.controlCorners)).frame(width: size, height: size)
    }
}

struct ColorCheckerboard: View {
    @Environment(\.configuredTheme.colorEditor.checkerboardTile) private var stated
    @Environment(\.resolvedPalette) private var palette

    var body: some View {
        let (light, dark, tile) = (palette[.canvas].swiftUIColor, palette[.border].swiftUIColor, max(stated, 1))
        Image(size: CGSize(width: 2 * tile, height: 2 * tile)) { context in
            context.fill(Path(CGRect(x: 0, y: 0, width: 2 * tile, height: 2 * tile)), with: .color(light))
            context.fill(Path { $0.addRects([CGRect(x: tile, y: 0, width: tile, height: tile), CGRect(x: 0, y: tile, width: tile, height: tile)]) }, with: .color(dark))
        }.resizable(resizingMode: .tile).accessibilityHidden(true)
    }
}
