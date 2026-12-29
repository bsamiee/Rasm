public import Color
public import CoreFoundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceStyle: Equatable, Sendable {
    public enum Tier: Hashable, Sendable {
        case panel
        case clearPanel
        case notch(isExpanded: Bool)
        case control(isInteractive: Bool? = nil)
        case field(isFocused: Bool = false)
        case accent(AdaptiveColor? = nil)
        case wash(SolvedColorScheme.Role)
        case material(Thickness = .regular)
        case opaque(SolvedColorScheme.Role = .surface)
    }

    public enum Thickness: String, CaseIterable, Codable, Hashable, Sendable {
        case ultraThin
        case thin
        case regular
        case thick
        case ultraThick
        case bar

        public var material: Material {
            switch self {
            case .ultraThin: .ultraThin
            case .thin: .thin
            case .regular: .regular
            case .thick: .thick
            case .ultraThick: .ultraThick
            case .bar: .bar
            }
        }
    }

    @MemberwiseInit(.public) public struct Layer: Equatable, Sendable {
        public var glass: Glass = .regular
        public var backdrop: SolvedColorScheme.Role? = nil
        public var backdropOpacity: Double = 1
        public var opaqueFill: SolvedColorScheme.Role = .surface
        public var elevation: Elevation.Level? = .flat
    }

    @MemberwiseInit(.public) public struct Notch: Equatable, Sendable {
        public var compactFill: SwiftUI.Color = .black
        public var expandedGlass: Glass = .clear.tint(.black.opacity(0.65))
        public var expandedFill: Gradient = .init(stops: [
            .init(color: .black.opacity(0.85), location: 0), .init(color: .black.opacity(0.60), location: 0.45), .init(color: .black.opacity(0.35), location: 0.8), .init(color: .clear, location: 1)
        ])
        public var concaveTopCornerRadius: CGFloat = -12
        public var bottomCornerRadius: CGFloat = 18
        public var floatingGap: CGFloat = 8
        public var peekHeight: CGFloat = 120
        public var peekCornerRadius: CGFloat = 22
        public var exteriorShadow: Elevation.Shadow = .init(radius: 14, yOffset: 4, opacity: 0.45)
    }

    public var panel: Layer = .init(opaqueFill: .panel, elevation: nil)
    public var clearPanel: Layer = .init(glass: .clear, backdrop: .scrim, opaqueFill: .panel, elevation: nil)
    public var control: Layer = .init()
    public var field: Layer = .init()
    public var accent: Layer = .init(glass: .clear, opaqueFill: .accent)
    public var notch: Notch = .init()
    public var prefersGlass: Bool = true
    public var isInteractive: Bool = true
    public var isConcentric: Bool = true
    public var fieldFocusWidth: CGFloat = 2
    public var washBorder: SolvedColorScheme.Role? = .borderSubtle
    public var opaqueBorder: SolvedColorScheme.Role? = .border
    public var materialFill: SolvedColorScheme.Role = .raisedSurface

    package func usesGlass(reduceTransparency: Bool) -> Bool { prefersGlass && !reduceTransparency }
}

private struct SurfaceModifier<Outline: Shape>: ViewModifier {
    private struct Drawing {
        var glass = Glass.identity
        var fill: AnyShapeStyle?
        var border: AnyShapeStyle?
        var borderWidth: CGFloat?
        var elevation: Elevation.Level? = .flat
        var ground: AdaptiveColor?
    }

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isOnGlass) private var isOnGlass
    @Environment(\.surfaceShadowEdges) private var shadowEdges
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.hairlineWidth) private var hairline

    let tier: SurfaceStyle.Tier?
    let outline: Outline
    let elevation: Elevation.Level?

    private var drawing: Drawing {
        let (colors, style) = (theme.colors, theme.surface)
        let usesGlass = style.usesGlass(reduceTransparency: reduceTransparency)
        let edge = style.opaqueBorder.flatMap { role in usesGlass && contrast == .standard ? nil : AnyShapeStyle(colors[role]) }
        func layer(_ layer: SurfaceStyle.Layer, tint: AdaptiveColor? = nil, onGlass: AnyShapeStyle?, isInteractive: Bool? = nil) -> Drawing {
            let glass = isInteractive.map { layer.glass.interactive(isEnabled && $0) } ?? layer.glass
            return switch (usesGlass, isOnGlass) {
            case (true, false):
                Drawing(
                    glass: tint.map { glass.tint($0.swiftUIColor) } ?? glass, fill: layer.backdrop.map { AnyShapeStyle(colors[$0].opacity(layer.backdropOpacity)) }, border: edge,
                    elevation: layer.elevation)
            case (true, true): Drawing(fill: onGlass, border: edge, elevation: layer.elevation)
            case (false, _): Drawing(fill: AnyShapeStyle(tint ?? colors[layer.opaqueFill]), border: edge, elevation: layer.elevation)
            }
        }
        switch tier {
        case nil: return Drawing()
        case .panel: return layer(style.panel, onGlass: AnyShapeStyle(colors[style.panel.opaqueFill]))
        case .clearPanel: return layer(style.clearPanel, onGlass: AnyShapeStyle(colors[style.clearPanel.opaqueFill]))
        case .control(let isInteractive): return layer(style.control, onGlass: AnyShapeStyle(.fill.tertiary), isInteractive: isInteractive ?? style.isInteractive)
        case .field(let isFocused):
            var drawing = layer(style.field, onGlass: AnyShapeStyle(.fill.quaternary), isInteractive: style.isInteractive)
            drawing.border = isFocused && style.fieldFocusWidth > 0 ? AnyShapeStyle(colors[.borderFocused]) : drawing.border
            drawing.borderWidth = isFocused ? max(style.fieldFocusWidth, hairline) : nil
            return drawing
        case .accent(let tint):
            let color = tint ?? colors.accent
            var drawing = layer(style.accent, tint: color, onGlass: AnyShapeStyle(color))
            drawing.ground = color
            return drawing
        case .notch(isExpanded: true) where usesGlass:
            return Drawing(glass: style.notch.expandedGlass, fill: AnyShapeStyle(LinearGradient(gradient: style.notch.expandedFill, startPoint: .top, endPoint: .bottom)))
        case .notch: return Drawing(fill: AnyShapeStyle(style.notch.compactFill), ground: AdaptiveColor(style.notch.compactFill))
        case .wash(let role): return Drawing(fill: AnyShapeStyle(colors[role]), border: style.washBorder.map { AnyShapeStyle(colors[$0]) })
        case .material(let thickness) where usesGlass: return Drawing(fill: AnyShapeStyle(thickness.material))
        case .material: return Drawing(fill: AnyShapeStyle(colors[style.materialFill]))
        case .opaque(let role):
            return Drawing(
                fill: AnyShapeStyle(colors[role]), border: style.opaqueBorder.map { AnyShapeStyle(colors[$0]) }, elevation: role == .raisedSurface ? nil : .flat,
                ground: SolvedColorScheme.Role.grounds.contains(role) ? nil : colors[role])
        }
    }

    func body(content: Content) -> some View {
        let drawing = drawing
        let shadows = theme.elevation[elevation ?? drawing.elevation ?? theme.elevation.baseLevel].filter { $0.opacity > 0 && ($0.radius > 0 || $0.xOffset != 0 || $0.yOffset != 0) }
        content.environment(\.surfaceShadowEdges, .all).environment(\.isOnGlass, isOnGlass || drawing.glass != .identity).modifier(Grounded(fill: drawing.ground)).overlay {
            drawing.border.map { outline.stroke($0, lineWidth: drawing.borderWidth ?? hairline).allowsHitTesting(false).accessibilityHidden(true) }
        }.glassEffect(drawing.glass, in: outline).background { drawing.fill.map { outline.fill($0).allowsHitTesting(false).accessibilityHidden(true) } }.background {
            let casting = ZStack {
                ForEach(shadows.enumerated(), id: \.offset) { _, shadow in
                    outline.fill(.black).shadow(color: theme.colors[shadow.role].swiftUIColor.opacity(shadow.opacity), radius: shadow.radius, x: shadow.xOffset, y: shadow.yOffset)
                }
            }.overlay { outline.fill(.white).blendMode(.destinationOut) }.compositingGroup().allowsHitTesting(false).accessibilityHidden(true)
            switch (shadows.isEmpty, shadowEdges) {
            case (true, _): EmptyView()
            case (false, .all): casting
            case (false, _):
                let fade = shadows.lazy.map(\.radius).max() ?? 0
                let reach = shadows.lazy.map { 3 * $0.radius + max(abs($0.xOffset), abs($0.yOffset)) }.max() ?? 0
                casting.mask { Rectangle().padding(shadowEdges, -reach).padding(Edge.Set.all.subtracting(shadowEdges), fade).blur(radius: fade / 2) }
            }
        }.contentShape([.interaction, .focusEffect], outline)
    }
}

private struct Grounded: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.themeAccent) private var accent
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    let fill: AdaptiveColor?

    func body(content: Content) -> some View {
        let color = fill.map { fill in fill.color(for: scheme, contrast: contrast).composited(over: theme.colors.canvas.color(for: scheme, contrast: contrast)) }
        var grounded = theme
        grounded.colors = color.map(theme.colors.grounded) ?? theme.colors
        return content.environment(\.theme, grounded).environment(\.themeAccent, color == nil ? accent : nil).environment(\.colorScheme, color.map(ColorScheme.init(on:)) ?? scheme)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceStyle.Tier {
    public static var control: Self { .control() }
    public static var field: Self { .field() }
}

extension EnvironmentValues {
    @Entry public var isOnGlass = false
    @Entry public var surfaceShadowEdges: Edge.Set = .all
}

extension View {
    public func grounded(on fill: AdaptiveColor?) -> some View { modifier(Grounded(fill: fill)) }

    public func surface(_ tier: SurfaceStyle.Tier?, in outline: some Shape = ConcentricRectangle(), elevation: Elevation.Level? = nil) -> some View {
        modifier(SurfaceModifier(tier: tier, outline: outline, elevation: elevation))
    }
}
