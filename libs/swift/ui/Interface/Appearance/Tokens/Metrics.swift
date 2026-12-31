public import Color
public import CoreFoundation
internal import Encoding
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum Density: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case compact
    case regular
    case comfortable

    public var metrics: (spacing: SpacingScale, radii: CornerRadii) {
        switch self {
        case .compact: (.compact, .compact)
        case .regular: (.regular, .regular)
        case .comfortable: (.comfortable, .comfortable)
        }
    }
}

@MemberwiseInit(.public) public struct SpacingScale: Codable, Hashable, Sendable {
    public static let compact = Self(sm: 6, md: 8, lg: 12, xl: 16, xxl: 24, item: 4, section: 12, contentPadding: 8)
    public static let regular = Self()
    public static let comfortable = Self(xxs: 4, xs: 6, sm: 10, md: 16, lg: 20, xl: 28, xxl: 40, item: 10, section: 20, contentPadding: 16)

    public var xxs: CGFloat = 2
    public var xs: CGFloat = 4
    public var sm: CGFloat = 8
    public var md: CGFloat = 12
    public var lg: CGFloat = 16
    public var xl: CGFloat = 24
    public var xxl: CGFloat = 32
    public var item: CGFloat = 8
    public var section: CGFloat = 16
    public var contentPadding: CGFloat = 12
}

@MemberwiseInit(.public) public struct CornerRadii: Codable, Hashable, Sendable {
    public enum Tier: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case control
        case card
        case panel
        case sheet
        case pill

        fileprivate var path: WritableKeyPath<CornerRadii, CGFloat> {
            switch self {
            case .control: \.control
            case .card: \.card
            case .panel: \.panel
            case .sheet: \.sheet
            case .pill: \.pill
            }
        }
    }

    public enum Style: Hashable, Sendable {
        case themed(Tier)
        case concentric
        case concentricMinimum(CGFloat)
        case fixed(CGFloat)
        case capsule(maximumRadius: CGFloat? = nil)

        func resolved(in theme: Theme) -> Self {
            switch self {
            case .themed(let tier): theme.cornerStyle(for: tier)
            case .concentric, .concentricMinimum, .fixed, .capsule: self
            }
        }

        var edgeCornerStyle: Edge.Corner.Style {
            switch self {
            case .themed(let tier): Theme.system.cornerStyle(for: tier).edgeCornerStyle
            case .concentric: .concentric
            case .concentricMinimum(let minimum): .concentric(minimum: .fixed(minimum))
            case .fixed(let radius): .fixed(radius)
            case .capsule(let maximum): .fixed(maximum ?? .infinity)
            }
        }
    }

    public static let compact = Self(control: 5, card: 8, panel: 10, sheet: 14)
    public static let regular = Self()
    public static let comfortable = Self(control: 8, card: 12, panel: 16, sheet: 22)

    public var control: CGFloat = 6
    public var card: CGFloat = 10
    public var panel: CGFloat = 14
    public var sheet: CGFloat = 18
    public var pill: CGFloat = 999

    public subscript(tier: Tier) -> CGFloat {
        get { self[keyPath: tier.path] }
        set { self[keyPath: tier.path] = newValue }
    }
}

@MemberwiseInit(.public) public struct ControlMetrics: Codable, Hashable, Sendable {
    public var focusRingWidth: CGFloat = 2
    public var increasedContrastFocusRingWidth: CGFloat = 3
    public var increasedContrastHairlineScale: CGFloat = 2
    public var validationBorderMultiplier: CGFloat = 1.5
    public var disabledOpacity: Double = 0.45
    public var inactiveOpacity: Double = 0.65
    public var subtleOpacity: Double = 0.15
    public var pressScaleFactor: CGFloat = 0.98
    public var dirtyIndicatorSize: CGFloat = 6
    public var fieldVerticalInset: CGFloat = 6
    public var pageIndicatorActiveDiameter: CGFloat = 9
    public var pageIndicatorInactiveDiameter: CGFloat = 7
    public var pageIndicatorClippedDiameter: CGFloat = 4
    public var pageIndicatorHitTarget: CGFloat = 22

    func focusRingWidth(for contrast: ColorSchemeContrast) -> CGFloat { contrast == .increased ? increasedContrastFocusRingWidth : focusRingWidth }
    func hairlineWidth(pixelLength: CGFloat, contrast: ColorSchemeContrast) -> CGFloat { contrast == .increased ? pixelLength * increasedContrastHairlineScale : pixelLength }
}

@MemberwiseInit(.public) public struct PanelMetrics: Codable, Hashable, Sendable {
    public var fallbackSize: CGSize = .init(width: 320, height: 240)
    public var popoverMinWidth: CGFloat = 220
    public var popoverIdealWidth: CGFloat = 320
    public var contextMenuVerticalOffset: CGFloat = 4
    public var statusItemMargin: CGFloat = 4
    public var dialogWidth: ClosedRange<CGFloat> = 280...420
    public var promptWidth: ClosedRange<CGFloat> = 300...440
    public var choiceWidth: ClosedRange<CGFloat> = 280...460
    public var choiceMaxHeight: CGFloat = 320
    public var drawerGripSize: CGSize = .init(width: 28, height: 4)
    public var drawerGripDepth: CGFloat = 24
    public var drawerDismissVelocity: CGFloat = 320
    public var drawerDismissDistance: CGFloat = Overlay.Swipe(toward: []).distance
    public var drawerScrollHandoffDistance: CGFloat = 6
    public var sidebarWidth: CGFloat = 220
    public var commandPaletteSize: CGSize = .init(width: 560, height: 360)
}

@MemberwiseInit(.public) public struct Elevation: Codable, Hashable, Sendable {
    public enum Level: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case flat
        case raised
        case floating
        case overlay
        case modal
    }

    @MemberwiseInit(.public) public struct Shadow: Codable, Hashable, Sendable {
        public var role: SolvedColorScheme.Role = .shadow
        public var radius: CGFloat = 0
        public var xOffset: CGFloat = 0
        public var yOffset: CGFloat = 0
        public var opacity: Double = 0

        var isVisible: Bool { opacity > 0 && (radius > 0 || xOffset != 0 || yOffset != 0) }
        var reach: CGSize { CGSize(width: 3 * radius + abs(xOffset), height: 3 * radius + abs(yOffset)) }

        fileprivate var isReadable: Bool { radius >= 0 && opacity.isFinite && [radius, xOffset, yOffset].allSatisfy(\.isFinite) }
    }

    public var shadows: [Level: [Shadow]] = [
        .raised: [Shadow(radius: 4, yOffset: 1, opacity: 0.08)], .floating: [Shadow(radius: 12, yOffset: 4, opacity: 0.14)], .overlay: [Shadow(radius: 20, yOffset: 8, opacity: 0.20)],
        .modal: [Shadow(radius: 32, yOffset: 14, opacity: 0.28)]
    ]
    public var baseLevel: Level = .floating
    public var shadowScale: CGFloat = 1

    public subscript(level: Level) -> [Shadow] {
        (shadows[level] ?? []).map { shadow in
            Shadow(role: shadow.role, radius: shadow.radius * shadowScale, xOffset: shadow.xOffset * shadowScale, yOffset: shadow.yOffset * shadowScale, opacity: shadow.opacity)
        }
    }
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct MetricsOverride: Codable, Hashable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case density
        case itemSpacing
        case contentPadding
        case radii
        case shadows
    }

    public var density: Density?
    public var itemSpacing: CGFloat?
    public var contentPadding: CGFloat?
    public var radii: [CornerRadii.Tier: CGFloat] = [:]
    public var shadows: [Elevation.Level: [Elevation.Shadow]] = [:]

    public init(from decoder: any Decoder) throws(any Error) {
        try decoder.rejectUnknownKeys(CodingKeys.self)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let length = { (key: CodingKeys) throws(any Error) -> CGFloat? in
            switch try fields.decodeIfPresent(CGFloat.self, forKey: key) {
            case let negative? where negative < 0: throw DecodingError.dataCorruptedError(forKey: key, in: fields, debugDescription: "Negative length")
            case let value: value
            }
        }
        let radii = try fields.decodeIfPresent([CornerRadii.Tier: CGFloat].self, forKey: .radii) ?? [:]
        let shadows = try fields.decodeIfPresent([Elevation.Level: [Elevation.Shadow]].self, forKey: .shadows) ?? [:]
        let hasReadableShadows = shadows.values.joined().allSatisfy(\.isReadable)
        switch (radii.values.allSatisfy { radius in radius >= 0 }, hasReadableShadows) {
        case (false, _): throw DecodingError.dataCorruptedError(forKey: .radii, in: fields, debugDescription: "Negative length")
        case (true, false): throw DecodingError.dataCorruptedError(forKey: .shadows, in: fields, debugDescription: "Negative length")
        case (true, true):
            try self.init(density: fields.decodeIfPresent(Density.self, forKey: .density), itemSpacing: length(.itemSpacing), contentPadding: length(.contentPadding), radii: radii, shadows: shadows)
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(density, forKey: .density)
        try fields.encodeIfPresent(itemSpacing?.nonnegativeFinite, forKey: .itemSpacing)
        try fields.encodeIfPresent(contentPadding?.nonnegativeFinite, forKey: .contentPadding)
        let radii = radii.compactMapValues(\.nonnegativeFinite)
        let shadows = shadows.compactMapValues { stated in
            let readable = stated.filter(\.isReadable)
            return readable.isEmpty && !stated.isEmpty ? nil : readable
        }
        try fields.encodeIfPresent(radii.isEmpty ? nil : radii, forKey: .radii)
        try fields.encodeIfPresent(shadows.isEmpty ? nil : shadows, forKey: .shadows)
    }

    public func merging(over inherited: Self?) -> Self {
        Self(
            density: density ?? inherited?.density, itemSpacing: itemSpacing ?? inherited?.itemSpacing, contentPadding: contentPadding ?? inherited?.contentPadding,
            radii: (inherited?.radii ?? [:]).merging(radii) { _, own in own }, shadows: (inherited?.shadows ?? [:]).merging(shadows) { _, own in own })
    }
}

private struct ConcentricScrollIndicatorsModifier: ViewModifier {
    @Environment(\.containerCornerRadii) private var radii

    let edges: Edge.Set

    func body(content: Content) -> some View {
        let top = edges.contains(.top) ? max(0, radii.topTrailing) : 0
        let bottom = edges.contains(.bottom) ? max(0, radii.bottomTrailing) : 0
        let leading = edges.contains(.leading) ? max(0, radii.bottomLeading) : 0
        let trailing = edges.contains(.trailing) ? max(0, radii.bottomTrailing) : 0
        return content.contentMargins(.top, top, for: .scrollIndicators).contentMargins(.bottom, bottom, for: .scrollIndicators).contentMargins(.leading, leading, for: .scrollIndicators)
            .contentMargins(.trailing, trailing, for: .scrollIndicators)
    }
}

private struct HairlineBorderModifier<Border: View>: ViewModifier {
    @Environment(\.hairlineWidth) private var hairline

    let widthMultiplier: CGFloat
    let stroke: (CGFloat) -> Border

    func body(content: Content) -> some View { content.overlay { stroke(hairline * widthMultiplier).opacity(widthMultiplier > 0 ? 1 : 0).allowsHitTesting(false).accessibilityHidden(true) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var containerCornerRadii = RectangleCornerRadii() }

extension View {
    public func containerCornerRadii(_ radii: RectangleCornerRadii) -> some View { environment(\.containerCornerRadii, radii) }
    public func concentricScrollIndicators(edges: Edge.Set = .vertical) -> some View { modifier(ConcentricScrollIndicatorsModifier(edges: edges)) }

    public func hairlineBorder(_ style: some ShapeStyle, in shape: some InsettableShape, widthMultiplier: CGFloat = 1.0) -> some View {
        modifier(HairlineBorderModifier(widthMultiplier: widthMultiplier) { shape.strokeBorder(style, lineWidth: $0) })
    }

    public func hairlineBorder(_ style: some ShapeStyle, in shape: some Shape = ConcentricRectangle(), widthMultiplier: CGFloat = 1.0) -> some View {
        modifier(HairlineBorderModifier(widthMultiplier: widthMultiplier) { shape.stroke(style, lineWidth: $0) })
    }
}
