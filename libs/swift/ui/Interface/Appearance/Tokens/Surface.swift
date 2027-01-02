internal import CasePaths
public import Color
public import CoreFoundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceStyle: Equatable, Sendable {
    @CasePathable @dynamicMemberLookup enum Ground: Hashable, Sendable {
        case canvas
        case visible(PerceptualColor)
        case unknown

        func resolved(in palette: ResolvedPalette) -> PerceptualColor? {
            switch self {
            case .canvas: palette.visibleCanvas
            case .visible(let fill): fill
            case .unknown: nil
            }
        }

        func compositing(_ paint: PerceptualColor, in palette: @autoclosure () -> ResolvedPalette) -> Self {
            paint.alpha == 1 ? .visible(paint) : resolved(in: palette()).map { base in .visible(paint.composited(over: base)) } ?? .unknown
        }
    }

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
        public var nestedFill: AdaptiveColor? = nil
        public var elevation: Elevation.Level? = .flat
    }

    @MemberwiseInit(.public) public struct Notch: Equatable, Sendable {
        public var compactFill: SwiftUI.Color = .black
        public var expandedGlass: Glass = .clear.tint(.black.opacity(0.65))
        public var expandedFill: Gradient = .init(stops: [
            .init(color: .black.opacity(0.85), location: 0), .init(color: .black.opacity(0.60), location: 0.45), .init(color: .black.opacity(0.35), location: 0.8), .init(color: .clear, location: 1)
        ])
        public var fade: Gradient = .init(stops: [
            .init(color: .black, location: 0), .init(color: .black, location: 0.72), .init(color: .black.opacity(0.65), location: 0.90), .init(color: .clear, location: 1)
        ])
        public var spacing: CGFloat? = nil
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

    func usesGlass(reduceTransparency: Bool) -> Bool { prefersGlass && !reduceTransparency }
}

extension SurfaceStyle.Tier {
    public static var control: Self { .control() }
    public static var field: Self { .field() }
}

struct SurfaceDrawing {
    enum Paint {
        case solid(AdaptiveColor, opacity: Double = 1)
        case varying(AnyShapeStyle)

        var style: AnyShapeStyle {
            switch self {
            case .solid(let color, let opacity): AnyShapeStyle(color.opacity(opacity))
            case .varying(let style): style
            }
        }
    }

    var glass = Glass.identity
    var paints: [Paint] = []
    var border: AnyShapeStyle?
    var borderWidth: CGFloat?
    var elevation: Elevation.Level? = .flat
    var adaptsInk = false
    var standsOnHostGlass = false

    var isGlass: Bool { standsOnHostGlass || glass != .identity }

    func ground(in environment: EnvironmentValues) -> SurfaceStyle.Ground {
        lazy var palette = environment.resolvedPalette
        return isGlass
            ? .unknown
            : paints.reduce(environment.surfaceGround) { ground, paint in
                switch paint {
                case .solid(let color, let opacity):
                    let fill = color.color(in: environment)
                    return ground.compositing(fill.withAlpha(fill.alpha * opacity), in: palette)
                case .varying: return .unknown
                }
            }
    }
}

struct SurfaceModifier<Outline: Shape>: ViewModifier {
    enum Backing {
        case tier(SurfaceStyle.Tier?)
        case chrome(PanelChromeConfiguration, isNative: Bool)
    }

    @Environment(\.configuredTheme.surface) private var style
    @Environment(\.configuredTheme.elevation) private var levels
    @Environment(\.theme.colors) private var colors
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isOnGlass) private var isOnGlass
    @Environment(\.surfaceShadowEdges) private var shadowEdges
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceHighlightingEffects) private var reduceHighlights
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.hairlineWidth) private var hairline

    let backing: Backing
    let outline: Outline
    let elevation: Elevation.Level?

    private var usesGlass: Bool { style.usesGlass(reduceTransparency: reduceTransparency) }

    private var drawing: SurfaceDrawing {
        switch backing {
        case .tier(let tier): return tier.map(drawing) ?? SurfaceDrawing()
        case .chrome(_, isNative: true): return SurfaceDrawing(standsOnHostGlass: true)
        case .chrome(let chrome, _) where chrome.glassStyle == nil: return SurfaceDrawing()
        case .chrome(let chrome, _):
            var panel = drawing(style[keyPath: chrome.layer], tint: chrome.tint, isInteractive: chrome.isInteractive ?? style.isInteractive)
            panel.elevation = .flat
            return panel
        }
    }

    func body(content: Content) -> some View {
        let drawing = drawing
        let shadows = levels[elevation ?? drawing.elevation ?? levels.baseLevel].filter(\.isVisible)
        content.environment(\.surfaceShadowEdges, .all).transformEnvironment(\.self) { environment in environment = environment.standing(on: drawing) }.overlay {
            drawing.border.map { outline.stroke($0, lineWidth: drawing.borderWidth ?? hairline).allowsHitTesting(false).accessibilityHidden(true) }
        }.glassEffect(drawing.glass, in: outline).background {
            ZStack { ForEach(drawing.paints.enumerated(), id: \.offset) { _, paint in outline.fill(paint.style) } }.allowsHitTesting(false).accessibilityHidden(true)
        }.background {
            let casting = ExteriorShadow(outline: outline, shadows: shadows)
            switch (shadows.isEmpty || shadowEdges.isEmpty, shadowEdges) {
            case (true, _): EmptyView()
            case (false, .all): casting
            case (false, _):
                let fade = shadows.lazy.map(\.radius).max() ?? 0
                let reach = shadows.lazy.map { shadow in max(shadow.reach.width, shadow.reach.height) }.max() ?? 0
                casting.mask { Rectangle().padding(shadowEdges, -reach).padding(Edge.Set.all.subtracting(shadowEdges), fade).blur(radius: fade / 2) }
            }
        }.contentShape([.interaction, .focusEffect], outline)
    }

    private func drawing(_ layer: SurfaceStyle.Layer, tint: SwiftUI.Color? = nil, isInteractive: Bool? = nil, nested: SurfaceDrawing.Paint? = nil) -> SurfaceDrawing {
        let edge = style.opaqueBorder.flatMap { role in usesGlass && contrast == .standard ? nil : AnyShapeStyle(colors[role]) }
        var tinted: Glass {
            let glass = isInteractive.map { layer.glass.interactive(isEnabled && !reduceHighlights && $0) } ?? layer.glass
            return tint.map { glass.tint($0) } ?? glass
        }
        var backdrop: SurfaceDrawing.Paint? { layer.backdrop.map { role in .solid(colors[role], opacity: layer.backdropOpacity) } }
        var solid: SurfaceDrawing.Paint { .solid(colors[layer.opaqueFill]) }
        return switch (usesGlass, isOnGlass) {
        case (true, false): SurfaceDrawing(glass: layer.glass == .identity ? .identity : tinted, paints: backdrop.map { [$0] } ?? [], border: edge, elevation: layer.elevation)
        case (true, true): SurfaceDrawing(paints: [layer.nestedFill.map { .solid($0) } ?? nested ?? solid], border: edge, elevation: layer.elevation)
        case (false, _): SurfaceDrawing(paints: [solid] + (tint.map { [.solid(AdaptiveColor($0))] } ?? []), border: edge, elevation: layer.elevation)
        }
    }

    private func drawing(of tier: SurfaceStyle.Tier) -> SurfaceDrawing {
        switch tier {
        case .panel: return drawing(style.panel)
        case .clearPanel: return drawing(style.clearPanel)
        case .control(let isInteractive): return drawing(style.control, isInteractive: isInteractive ?? style.isInteractive, nested: .varying(AnyShapeStyle(.fill.tertiary)))
        case .field(let isFocused):
            var field = drawing(style.field, isInteractive: style.isInteractive, nested: .varying(AnyShapeStyle(.fill.quaternary)))
            field.border = isFocused && style.fieldFocusWidth > 0 ? AnyShapeStyle(colors[.borderFocused]) : field.border
            field.borderWidth = isFocused ? max(style.fieldFocusWidth, hairline) : nil
            return field
        case .accent(let tint):
            let fill = tint ?? colors[style.accent.opaqueFill]
            var accent = drawing(style.accent, tint: fill.swiftUIColor, nested: .solid(fill))
            (accent.paints, accent.adaptsInk) = (usesGlass ? accent.paints : [.solid(fill)], true)
            return accent
        case .notch(isExpanded: true) where usesGlass:
            let gradient = LinearGradient(gradient: style.notch.expandedFill, startPoint: .top, endPoint: .bottom)
            return SurfaceDrawing(glass: isOnGlass ? .identity : style.notch.expandedGlass, paints: [.varying(AnyShapeStyle(gradient))])
        case .notch: return SurfaceDrawing(paints: [.solid(AdaptiveColor(style.notch.compactFill))], adaptsInk: true)
        case .wash(let role): return SurfaceDrawing(paints: [.solid(colors[role])], border: style.washBorder.map { AnyShapeStyle(colors[$0]) })
        case .material(let thickness): return SurfaceDrawing(paints: [usesGlass ? .varying(AnyShapeStyle(thickness.material)) : .solid(colors[style.materialFill])])
        case .opaque(let role):
            return SurfaceDrawing(
                paints: [.solid(colors[role])], border: style.opaqueBorder.map { AnyShapeStyle(colors[$0]) }, elevation: role == .raisedSurface ? nil : .flat,
                adaptsInk: !SolvedColorScheme.Role.surfaces.contains(role))
        }
    }
}

struct ExteriorShadow<Outline: Shape>: View {
    @Environment(\.theme.colors) private var colors

    let outline: Outline
    let shadows: [Elevation.Shadow]

    var body: some View {
        ZStack {
            ForEach(shadows.enumerated(), id: \.offset) { _, shadow in
                outline.fill(.black).shadow(color: colors[shadow.role].swiftUIColor.opacity(shadow.opacity), radius: shadow.radius, x: shadow.xOffset, y: shadow.yOffset)
            }
        }.overlay { outline.fill(.white).blendMode(.destinationOut) }.compositingGroup().allowsHitTesting(false).accessibilityHidden(true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var isOnGlass = false
    @Entry public var surfaceShadowEdges: Edge.Set = .all
    @Entry var surfaceGround: SurfaceStyle.Ground = .canvas

    fileprivate func standing(on drawing: SurfaceDrawing) -> Self {
        let ground = drawing.ground(in: self)
        let fill = drawing.adaptsInk && !drawing.paints.isEmpty ? ground.visible : nil
        var next =
            fill.map { color in
                var adapted = self
                adapted.theme.colors = theme.colors.grounded(on: color, in: self)
                (adapted.themeAccent, adapted.colorScheme) = (nil, ColorScheme(on: color))
                return adapted
            } ?? self
        (next.surfaceGround, next.isOnGlass) = (ground, isOnGlass || drawing.isGlass)
        return next
    }
}

extension View {
    public func grounded(on fill: AdaptiveColor?) -> some View {
        transformEnvironment(\.self) { environment in environment = fill.map { environment.standing(on: SurfaceDrawing(paints: [.solid($0)], adaptsInk: true)) } ?? environment }
    }

    public func surface(_ tier: SurfaceStyle.Tier?, in outline: some Shape = ConcentricRectangle(), elevation: Elevation.Level? = nil) -> some View {
        modifier(SurfaceModifier(backing: .tier(tier), outline: outline, elevation: elevation))
    }
}
