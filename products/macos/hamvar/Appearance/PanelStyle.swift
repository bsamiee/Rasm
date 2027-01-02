internal import Color
internal import Foundation
internal import Interface
private import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension RowMetrics {
    static let device = row(spacing: Theme.panel.spacing.xs, offset: Theme.panel.spacing.xs)
    static let detail = row(spacing: Theme.panel.spacing.xxs, offset: -Theme.panel.spacing.xs)

    private static func row(spacing: CGFloat, offset: CGFloat) -> Self {
        var insets = Theme.panel.menu.rowInsets
        (insets.top, insets.bottom) = (spacing, spacing)
        return Self(insets: insets, minimumHeight: Theme.panel.menu.rowHeight + offset)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Theme {
    fileprivate var tabs: TabRowStyle {
        let level = elevation.shadows[.raised]?.first ?? .init()
        let shadow = AdaptiveColor(light: .black.withAlpha(level.opacity), dark: .clear)
        let raised = SolvedColorScheme.Role.raisedSurface.shadow(.drop(color: shadow.swiftUIColor, radius: level.radius, x: level.xOffset, y: level.yOffset))
        return TabRowStyle(
            height: spacing.xxl, inset: 0, spacing: 0, track: AnyShapeStyle(.theme(.hover)), separator: AnyShapeStyle(.theme(.primary).opacity(controls.subtleOpacity)),
            fill: StateValue(nil, [.pressed: AnyShapeStyle(.theme(.pressed)), .selected: AnyShapeStyle(raised)]), ink: StateValue(.primary, [.disabled: .disabled]))
    }

    static let panel: Self = {
        func rgb(_ bytes: SIMD3<UInt8>) -> PerceptualColor { PerceptualColor(gamut: .sRGB, encoded: SIMD3<Double>(bytes) / Double(UInt8.max)) }
        func color(_ light: SIMD3<UInt8>, _ dark: SIMD3<UInt8>) -> AdaptiveColor { AdaptiveColor(light: rgb(light), dark: rgb(dark)) }
        let surface = AdaptiveColor(light: .white, dark: rgb(.init(39, 43, 48)))
        let ink = color(.init(22, 24, 27), .init(236, 238, 240))
        let secondary = color(.init(89, 97, 106), .init(162, 170, 178))
        let muted = color(.init(152, 160, 168), .init(108, 116, 124))
        func border(_ light: PerceptualColor, _ dark: PerceptualColor) -> AdaptiveColor {
            AdaptiveColor(light: light, dark: dark, lightIncreasedContrast: secondary.light, darkIncreasedContrast: secondary.dark)
        }
        func lift(_ fraction: Double, light: PerceptualColor? = nil) -> AdaptiveColor {
            AdaptiveColor(light: light ?? surface.light.mixed(with: ink.light, ratio: fraction, in: .encoded(.sRGB)), dark: surface.dark.mixed(with: ink.dark, ratio: fraction, in: .encoded(.sRGB)))
        }
        let paints: [SolvedColorScheme.Role: AdaptiveColor] = [
            .canvas: color(.init(238, 240, 242), .init(18, 20, 22)), .panel: color(.init(244, 245, 247), .init(29, 32, 36)), .surface: surface, .raisedSurface: lift(0.2, light: surface.light),
            .hover: lift(0.07), .pressed: lift(0.12), .selected: color(.init(226, 230, 234), .init(50, 56, 62)), .highlight: color(.init(180, 188, 196), .init(88, 96, 106)), .primary: ink,
            .secondary: secondary, .muted: muted, .borderSubtle: border(rgb(.init(215, 220, 225)), rgb(.init(58, 64, 71))), .border: border(.black.withAlpha(0.09), .white.withAlpha(0.07)),
            .shadow: AdaptiveColor(uniform: .black), .accent: color(.init(10, 122, 255), .init(47, 147, 255)), .info: color(.init(221, 95, 34), .init(255, 138, 61)),
            .success: color(.init(47, 168, 79), .init(53, 199, 89)), .warning: color(.init(217, 164, 0), .init(255, 214, 10)), .destructive: color(.init(224, 55, 45), .init(255, 69, 58))
        ]
        var spacing = SpacingScale.compact
        (spacing.section, spacing.contentPadding) = (spacing.md, spacing.lg)
        let row = EdgeInsets(top: spacing.xs, leading: spacing.contentPadding, bottom: spacing.xs, trailing: spacing.contentPadding)
        return Self(
            colors: Palette(.init(overrides: paints, chartOverride: [ink, secondary, muted])), spacing: spacing, radii: .init(card: spacing.lg, panel: spacing.xl, sheet: spacing.lg),
            surface: .init(control: .init(opaqueFill: .raisedSurface), prefersGlass: false, isConcentric: false, washBorder: nil), glyphSize: spacing.xl,
            symbolToggle: .init(diameter: spacing.xl + spacing.lg, symbolSize: spacing.xl, offOpacity: 1, surface: StateValue(nil)), adjustment: .init(coarse: [], fine: .shift, bypass: .command),
            slider: .init(
                layout: .centered(), trackShape: .control, spacing: spacing.sm, thumbDiameter: spacing.xl, trackPadding: spacing.sm / 2, trackLength: PanelMetrics().popoverIdealWidth / 2,
                trackColor: .selected, fillColor: .highlight),
            keyCap: .init(weight: .medium, padding: CGSize(width: spacing.xs, height: 0), minimumSide: spacing.xl + spacing.xs, spacing: spacing.sm / 2, fill: .hover, ink: .primary, outline: .muted),
            menu: .init(rowInsets: row, rowHeight: spacing.xxl + spacing.lg, highlightInset: 0, sectionSpacing: spacing.section))
    }()
}

extension View {
    func panelStyle() -> some View {
        alignedColumns().textRole(.body).foregroundStyle(.theme(.primary)).tint(SolvedColorScheme.Role.primary).toggleStyle(.switch).labeledContentStyle(.adaptive(contentLimit: 1)).tabRowStyle(
            Theme.panel.tabs
        ).disclosureGroupStyle(.header(edge: .leading, target: .indicator, heading: .body))
    }
}
