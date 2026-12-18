internal import Color
public import CoreFoundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SelectionStrength: Hashable, Sendable {
    case hover
    case pressed
    case highlight
    case selected
    case danger

    fileprivate var wash: Palette.InteractionWash {
        switch self {
        case .hover: .hover
        case .pressed: .pressed
        case .highlight: .highlight
        case .selected: .selected
        case .danger: .dangerSurface
        }
    }
}

public enum TrackMaterial: String, CaseIterable, Codable, Hashable, Sendable {
    case regular
    case thin
    case ultraThin
    case thick
    case bar

    public var swiftUIMaterial: Material {
        switch self {
        case .regular: .regularMaterial
        case .thin: .thinMaterial
        case .ultraThin: .ultraThinMaterial
        case .thick: .thickMaterial
        case .bar: .bar
        }
    }
}

public enum NotchState: Hashable, Sendable {
    case compact
    case expanded
}

public enum SurfaceInteractivity: Hashable, Sendable {
    case automatic
    case interactive
    case passive

    func isInteractive(in configuration: SurfaceConfiguration, isEnabled: Bool) -> Bool {
        switch (self, isEnabled) {
        case (_, false), (.passive, true): false
        case (.automatic, true): configuration.interactiveGlassByDefault
        case (.interactive, true): true
        }
    }
}

public enum FieldFocusState: Hashable, Sendable {
    case unfocused
    case focused
}

public enum SurfaceTier: Hashable, Sendable {
    case panel
    case clearPanel
    case notchBezel(NotchState)
    case control(interactivity: SurfaceInteractivity = .automatic)
    case field(focus: FieldFocusState = .unfocused)
    case accent(AdaptiveColor? = nil)
    case selection(strength: SelectionStrength)
    case track(TrackMaterial = .regular)
    case opaque(Palette.Role = .surface)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SurfaceConfiguration: Equatable, Sendable {
    public enum GlassRole: Hashable, Sendable {
        case panel
        case clearPanel
        case control
        case field
        case accent

        fileprivate var defaultGlass: Glass {
            switch self {
            case .panel, .control, .field: .regular
            case .clearPanel, .accent: .clear
            }
        }

        package var opaqueBacking: Palette.Role {
            switch self {
            case .panel, .clearPanel: .panel
            case .control, .field: .surface
            case .accent: .accent
            }
        }
    }

    public struct Notch: Equatable, Sendable {
        public static let hardware = Self(
            compactFill: .black, expandedGlass: .clear.tint(.black.opacity(0.65)),
            expandedFill: .init(stops: [
                .init(color: .black.opacity(0.85), location: 0), .init(color: .black.opacity(0.60), location: 0.45), .init(color: .black.opacity(0.35), location: 0.8),
                .init(color: .clear, location: 1)
            ]))

        public var compactFill: SwiftUI.Color
        public var expandedGlass: Glass
        public var expandedFill: Gradient
        public var concaveTopCornerRadius: CGFloat
        public var convexTopCornerRadius: CGFloat
        public var bottomCornerRadius: CGFloat
        public var exteriorShadowRadius: CGFloat
        public var exteriorShadowOpacity: Double
        public var exteriorShadowYOffset: CGFloat

        public init(
            compactFill: SwiftUI.Color, expandedGlass: Glass, expandedFill: Gradient, concaveTopCornerRadius: CGFloat = -12, convexTopCornerRadius: CGFloat = 8, bottomCornerRadius: CGFloat = 18,
            exteriorShadowRadius: CGFloat = 14, exteriorShadowOpacity: Double = 0.45, exteriorShadowYOffset: CGFloat = 4
        ) {
            self.compactFill = compactFill
            self.expandedGlass = expandedGlass
            self.expandedFill = expandedFill
            self.concaveTopCornerRadius = concaveTopCornerRadius.isFinite ? concaveTopCornerRadius : -12
            self.convexTopCornerRadius = convexTopCornerRadius.isFinite ? max(0, convexTopCornerRadius) : 8
            self.bottomCornerRadius = bottomCornerRadius.isFinite ? max(0, bottomCornerRadius) : 18
            self.exteriorShadowRadius = exteriorShadowRadius.isFinite ? max(0, exteriorShadowRadius) : 14
            self.exteriorShadowOpacity = exteriorShadowOpacity.isFinite ? min(max(exteriorShadowOpacity, 0), 1) : 0.45
            self.exteriorShadowYOffset = exteriorShadowYOffset.isFinite ? exteriorShadowYOffset : 4
        }
    }

    public static let `default` = Self()

    public var defaultDensity: Density
    public var usesConcentricCorners: Bool
    public var interactiveGlassByDefault: Bool
    public var prefersGlass: Bool
    public var glass: [GlassRole: Glass]
    public var notch: Notch
    public let fieldFocusWidth: CGFloat
    public var selectionBorder: Palette.Role?
    public var opaqueBorder: Palette.Role?

    public init(
        defaultDensity: Density = .regular, usesConcentricCorners: Bool = true, interactiveGlassByDefault: Bool = true, prefersGlass: Bool = true, glass: [GlassRole: Glass] = [:],
        notch: Notch = .hardware, fieldFocusWidth: CGFloat = 2, selectionBorder: Palette.Role? = .borderSubtle, opaqueBorder: Palette.Role? = .border
    ) {
        self.defaultDensity = defaultDensity
        self.usesConcentricCorners = usesConcentricCorners
        self.interactiveGlassByDefault = interactiveGlassByDefault
        self.prefersGlass = prefersGlass
        self.glass = glass
        self.notch = notch
        self.fieldFocusWidth = fieldFocusWidth.isFinite ? max(0, fieldFocusWidth) : 2
        self.selectionBorder = selectionBorder
        self.opaqueBorder = opaqueBorder
    }

    public subscript(role: GlassRole) -> Glass {
        get { glass[role] ?? role.defaultGlass }
        set { glass[role] = newValue }
    }

    package func usesGlass(reduceTransparency: Bool) -> Bool { prefersGlass && !reduceTransparency }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SurfaceTierModifier<Outline: Shape>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.pixelLength) private var pixelLength

    let tier: SurfaceTier
    let outline: Outline
    let level: Elevation.Level?

    func body(content: Content) -> some View {
        let colors = theme.colors
        let surface = theme.surface
        let allowsGlass = surface.usesGlass(reduceTransparency: reduceTransparency)
        let selected: Elevation.Level? =
            switch (level, tier) {
            case (let level?, _): level
            case (nil, .panel), (nil, .clearPanel), (nil, .opaque(.raisedSurface)): nil
            default: .flat
            }
        let shadow = theme.elevation.metrics(for: selected)
        func treatment(_ role: SurfaceConfiguration.GlassRole, tint: AdaptiveColor? = nil, interactive: SurfaceInteractivity? = nil) -> (Glass, AnyShapeStyle?) {
            let glass = surface[role]
            let system = interactive.map { policy in glass.interactive(policy.isInteractive(in: surface, isEnabled: isEnabled)) } ?? glass
            return allowsGlass
                ? (tint.map { color in system.tint(color.swiftUIColor) } ?? system, role == .clearPanel ? AnyShapeStyle(colors.scrim) : nil)
                : (.identity, AnyShapeStyle(tint ?? colors[role.opaqueBacking]))
        }
        let (glass, backing): (Glass, AnyShapeStyle?) =
            switch tier {
            case .panel: treatment(.panel)
            case .clearPanel: treatment(.clearPanel)
            case .notchBezel(.compact): (.identity, AnyShapeStyle(surface.notch.compactFill))
            case .notchBezel(.expanded):
                allowsGlass
                    ? (surface.notch.expandedGlass, AnyShapeStyle(LinearGradient(gradient: surface.notch.expandedFill, startPoint: .top, endPoint: .bottom)))
                    : (.identity, AnyShapeStyle(surface.notch.compactFill))
            case .control(let interactivity): treatment(.control, interactive: interactivity)
            case .field: treatment(.field, interactive: .automatic)
            case .accent(let tint): treatment(.accent, tint: tint ?? colors.accent)
            case .selection(let strength): (.identity, AnyShapeStyle(colors[strength.wash]))
            case .track(let material): (.identity, allowsGlass ? AnyShapeStyle(material.swiftUIMaterial) : AnyShapeStyle(colors.raisedSurface))
            case .opaque(let role): (.identity, AnyShapeStyle(colors[role]))
            }
        let border: (color: AnyShapeStyle, width: CGFloat)? =
            switch tier {
            case .field(.focused) where surface.fieldFocusWidth > 0:
                (AnyShapeStyle(colors.foreground(colors.accent, on: colors.surface, requirement: .ui)), max(surface.fieldFocusWidth, hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast)))
            case .selection: surface.selectionBorder.map { (AnyShapeStyle(colors[$0]), hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast)) }
            case .opaque: surface.opaqueBorder.map { (AnyShapeStyle(colors[$0]), hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast)) }
            default: nil
            }

        return content.background { backing.map { outline.fill($0).allowsHitTesting(false).accessibilityHidden(true) } }.overlay {
            border.map { treatment in outline.stroke(treatment.color, lineWidth: treatment.width).allowsHitTesting(false).accessibilityHidden(true) }
        }.glassEffect(glass, in: outline).background {
            let shadowSpec = shadow.radius.isFinite && shadow.radius > 0 && shadow.opacity > 0 ? shadow : nil
            shadowSpec.map { shadow in
                outline.fill(.black).shadow(color: colors.shadow.swiftUIColor.opacity(shadow.opacity), radius: shadow.radius, y: shadow.yOffset).overlay {
                    outline.fill(.white).blendMode(.destinationOut)
                }.compositingGroup().allowsHitTesting(false).accessibilityHidden(true)
            }
        }.contentShape([.interaction, .focusEffect], outline)
    }
}

public struct PanelSections<Primary: View, Results: View>: View {
    @Environment(\.theme) private var theme
    private let containerSpacing: CGFloat?
    private let sectionSpacing: CGFloat?
    private let primary: Primary
    private let results: Results?

    public init(containerSpacing: CGFloat? = nil, sectionSpacing: CGFloat? = nil, showsResults: Bool = true, @ContentBuilder primary: () -> Primary, @ContentBuilder results: () -> Results) {
        self.containerSpacing = containerSpacing
        self.sectionSpacing = sectionSpacing
        self.primary = primary()
        self.results = showsResults ? results() : nil
    }

    public var body: some View {
        let spacing = containerSpacing ?? theme.spacing.contentPadding
        VStack(alignment: .leading, spacing: sectionSpacing ?? theme.spacing.item) {
            GlassEffectContainer(spacing: spacing) { primary }
            results.map { results in GlassEffectContainer(spacing: spacing) { results } }
        }
    }
}

extension View {
    public func surface(_ tier: SurfaceTier, in outline: some Shape = ConcentricRectangle(), elevation: Elevation.Level? = nil) -> some View {
        modifier(SurfaceTierModifier(tier: tier, outline: outline, level: elevation))
    }
}
