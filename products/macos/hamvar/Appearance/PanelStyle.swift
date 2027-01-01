internal import Color
internal import Foundation
internal import Interface
private import OrderedCollections
internal import SwiftUI

// --- [VALUES] --------------------------------------------------------------------------

private let panelTabs: TabRowStyle = {
    let shadow = AdaptiveColor(light: .black.withAlpha(0.12), dark: .clear)
    let raised = SolvedColorScheme.Role.raisedSurface.shadow(.drop(color: shadow.swiftUIColor, radius: 2, y: 1))
    return TabRowStyle(
        height: 24, inset: 0, spacing: 0, track: AnyShapeStyle(.theme(.hover)), separator: AnyShapeStyle(.theme(.primary).opacity(0.22)),
        fill: StateValue(nil, [.pressed: AnyShapeStyle(.theme(.pressed)), .selected: AnyShapeStyle(raised)]), ink: StateValue(.primary, [.disabled: .disabled]))
}()

// --- [TYPES] ---------------------------------------------------------------------------

struct PanelSection<Content: View>: View {
    private let title: LocalizedStringResource?
    private let content: Content

    @Environment(\.theme) private var theme

    init(_ title: LocalizedStringResource? = nil, @ContentBuilder content: () -> Content) { (self.title, self.content) = (title, content()) }

    var body: some View {
        let row = theme.menu.rowInsets
        let margins = EdgeInsets(top: 0, leading: row.leading, bottom: 0, trailing: row.trailing)
        let card = theme.surfaceShape(.card)
        VStack(alignment: .leading, spacing: theme.spacing.section) {
            title.map { Text($0).textRole(.caption).fontWeight(.semibold).foregroundStyle(.theme(.secondary)).padding(margins).padding(.top, theme.spacing.sm).accessibilityHeading(.h2) }
            DividedStack(spacing: 0, dividerInsets: margins) { content }.frame(maxWidth: .infinity, alignment: .leading).clipShape(card).surface(.opaque(), in: card, elevation: .raised)
        }.accessibilityElement(children: .contain)
    }
}

enum PanelRow {
    case control
    case device
    case detail
}

private struct RowStyle: ViewModifier {
    @Environment(\.theme.menu) private var menu
    @Environment(\.theme.spacing) private var spacing

    let kind: PanelRow

    func body(content: Content) -> some View {
        let row = menu.rowInsets
        let (height, inset): (CGFloat, CGFloat?) =
            switch kind {
            case .control: (menu.rowHeight, nil)
            case .device: (menu.rowHeight + spacing.xs, spacing.xs)
            case .detail: (menu.rowHeight - spacing.xs, spacing.xxs)
            }
        let padding = EdgeInsets(top: inset ?? row.top, leading: row.leading, bottom: inset ?? row.bottom, trailing: row.trailing)
        content.padding(padding).frame(maxWidth: .infinity, minHeight: height, alignment: .leading).contentShape(.rect)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Theme {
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
        let row = EdgeInsets(top: 5, leading: spacing.contentPadding, bottom: 5, trailing: spacing.contentPadding)
        var elevation = Elevation()
        elevation.shadows[.raised] = [.init(radius: 2, yOffset: 1, opacity: 0.08)]
        return Self(
            colors: Palette(.init(overrides: paints, chartOverride: [ink, secondary, muted])), spacing: spacing, radii: .init(card: spacing.lg, panel: spacing.xl, sheet: spacing.lg),
            elevation: elevation, surface: .init(control: .init(opaqueFill: .raisedSurface), prefersGlass: false, isConcentric: false, washBorder: nil), glyphSize: 15,
            symbolToggle: .init(diameter: 28, symbolSize: 16, offOpacity: 1, surface: StateValue(nil)), adjustment: .init(coarse: [], fine: .shift, bypass: .command),
            slider: .init(
                layout: .centered(), trackShape: .control, spacing: spacing.sm, thumbDiameter: spacing.xl, trackPadding: spacing.sm / 2, trackLength: 150, trackColor: .selected, fillColor: .highlight),
            menu: .init(rowInsets: row, rowHeight: 36, highlightInset: 0, sectionSpacing: spacing.section))
    }()
}

extension View {
    func panelRow(_ kind: PanelRow = .control) -> some View { modifier(RowStyle(kind: kind)) }

    func panelStyle() -> some View {
        alignedColumns().textRole(.body).foregroundStyle(.theme(.primary)).tint(SolvedColorScheme.Role.primary).toggleStyle(.switch).labeledContentStyle(.adaptive(contentLimit: 1)).tabRowStyle(
            panelTabs
        ).disclosureGroupStyle(.header(edge: .leading, target: .indicator, heading: .body))
    }
}
