private import CasePathsCore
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

    public var metrics: (spacing: SpacingScale, radii: CornerRadii) { descriptor.metrics }

    var descriptor: (metrics: (spacing: SpacingScale, radii: CornerRadii), title: LocalizedStringResource) {
        switch self {
        case .compact: ((.compact, .compact), .compact)
        case .regular: ((SpacingScale(), CornerRadii()), .regular)
        case .comfortable: ((.comfortable, .comfortable), .comfortable)
        }
    }
}

@MemberwiseInit(.public) public struct SpacingScale: Codable, Hashable, Sendable {
    public static let compact = Self(sm: 6, md: 8, lg: 12, xl: 16, xxl: 24, item: 4, section: 12, contentPadding: 8)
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
    private enum CodingKeys: String, CodingKey {
        case control, card, panel, sheet
        case capsuleLimit = "capsule"
    }

    public enum Tier: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case control
        case card
        case panel
        case sheet
        case capsule

        var descriptor: (path: WritableKeyPath<CornerRadii, CGFloat>, title: LocalizedStringResource) {
            switch self {
            case .control: (\.control, .controlCorners)
            case .card: (\.card, .cardCorners)
            case .panel: (\.panel, .panelCorners)
            case .sheet: (\.sheet, .sheetCorners)
            case .capsule: (\.capsule, .capsuleCorners)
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

        func edgeCornerStyle(in theme: Theme) -> Edge.Corner.Style {
            switch self {
            case .themed(let tier): theme.cornerStyle(for: tier).edgeCornerStyle(in: theme)
            case .concentric: .concentric
            case .concentricMinimum(let minimum): .concentric(minimum: .fixed(minimum))
            case .fixed(let radius): .fixed(radius)
            case .capsule(let maximum): .fixed(maximum ?? .infinity)
            }
        }
    }

    public static let compact = Self(control: 5, card: 8, panel: 10, sheet: 14)
    public static let comfortable = Self(control: 8, card: 12, panel: 16, sheet: 22)

    public var control: CGFloat = 6
    public var card: CGFloat = 10
    public var panel: CGFloat = 14
    public var sheet: CGFloat = 18
    @Init(.public, label: "capsule") private var capsuleLimit: CGFloat? = nil

    public var capsule: CGFloat {
        get { capsuleLimit ?? .infinity }
        set { capsuleLimit = newValue == .infinity ? nil : newValue }
    }

    public subscript(tier: Tier) -> CGFloat {
        get { self[keyPath: tier.descriptor.path] }
        set { self[keyPath: tier.descriptor.path] = newValue }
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
    public var menuWidth: CGFloat = 420
    public var editorSize: CGSize = .init(width: 720, height: 640)
    public var hudSize: CGSize = .init(width: 320, height: 44)
    public var circularHUDAnchor: UnitPoint = .init(x: 0.5, y: 1.0 / 3)
    public var hudDiameter: CGFloat = 150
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
            let value = try fields.decodeIfPresent(CGFloat.self, forKey: key)
            try DecodingError.require(value == nil || value?.nonnegativeFinite != nil, .dataCorruptedError(forKey: key, in: fields, debugDescription: "Negative length"))
            return value
        }
        let radii = try fields.decodeIfPresent([CornerRadii.Tier: CGFloat].self, forKey: .radii) ?? [:]
        let shadows = try fields.decodeIfPresent([Elevation.Level: [Elevation.Shadow]].self, forKey: .shadows) ?? [:]
        try DecodingError.require(radii.values.allSatisfy { $0.nonnegativeFinite != nil }, .dataCorruptedError(forKey: .radii, in: fields, debugDescription: "Negative length"))
        try DecodingError.require(shadows.values.joined().allSatisfy(\.isReadable), .dataCorruptedError(forKey: .shadows, in: fields, debugDescription: "Invalid shadow"))
        try self.init(density: fields.decodeIfPresent(Density.self, forKey: .density), itemSpacing: length(.itemSpacing), contentPadding: length(.contentPadding), radii: radii, shadows: shadows)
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

private enum FirstTextMidlineAlignment: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { (context.height - context[.lastTextBaseline] + context[.firstTextBaseline]) / 2 }
}

private struct FirstTextMidlineGuide: ViewModifier {
    @Environment(\.theme.typography) private var typography
    @Environment(\.font) private var inherited
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.pixelLength) private var pixelLength

    let font: (Typography) -> Font?

    func body(content: Content) -> some View {
        let capHeight = Typography.capHeight(of: font(typography) ?? inherited ?? typography.body, in: fontContext)
        content.alignmentGuide(.firstTextMidline) { [pixelLength] dimensions in (dimensions[.firstTextBaseline] - capHeight / 2).rounded(toPixel: pixelLength) }
    }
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

extension BinaryFloatingPoint {
    var nonnegativeFinite: Self? { isFinite && self >= 0 ? self : nil }
    var positiveFinite: Self? { isFinite && self > 0 ? self : nil }
}

extension CGFloat { func rounded(toPixel pixelLength: Self) -> Self { pixelLength.positiveFinite.map { (self / $0).rounded() * $0 } ?? self } }

extension VerticalAlignment { public static let firstTextMidline = VerticalAlignment(FirstTextMidlineAlignment.self) }

extension View {
    public func firstTextMidlineGuide(font: Font? = nil, role: Typography.Role? = nil) -> some View {
        modifier(FirstTextMidlineGuide { typography in role.map { typography.font(for: $0, inheriting: font) } ?? font })
    }
}
