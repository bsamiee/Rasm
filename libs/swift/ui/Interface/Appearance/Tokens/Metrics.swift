public import CoreFoundation
internal import Encoding
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum Density: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case compact
    case regular
    case comfortable

    public var spacingScale: SpacingScale {
        switch self {
        case .compact: .compact
        case .regular: .regular
        case .comfortable: .comfortable
        }
    }

    public var cornerRadii: CornerRadii {
        switch self {
        case .compact: .compact
        case .regular: .regular
        case .comfortable: .comfortable
        }
    }
}

public enum SurfaceRadiusTier: String, CaseIterable, Codable, Hashable, Sendable {
    case control
    case card
    case panel
    case sheet
    case pill
}

public enum SurfaceCornerPolicy: Equatable, Sendable {
    case themed(SurfaceRadiusTier)
    case concentric
    case concentricMinimum(CGFloat)
    case fixed(CGFloat)
    case capsule(maximumRadius: CGFloat?)

    func resolved(in theme: Theme) -> Self {
        switch self {
        case .themed(let tier): theme.cornerPolicy(for: tier)
        default: self
        }
    }

    var cornerStyle: Edge.Corner.Style {
        switch self {
        case .themed: resolved(in: .system).cornerStyle
        case .concentric: .concentric
        case .concentricMinimum(let minimum): .concentric(minimum: .fixed(max(0, minimum)))
        case .fixed(let radius): .fixed(max(0, radius))
        case .capsule(let maximum): .fixed(max(0, maximum ?? .infinity))
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SpacingScale: Codable, Hashable, Sendable {
    // --- [PRESETS]

    public static let compact = Self(xxs: 2, xs: 4, sm: 6, md: 8, lg: 12, xl: 16, xxl: 24, item: 4, section: 12, contentPadding: 8)
    public static let regular = Self(xxs: 2, xs: 4, sm: 8, md: 12, lg: 16, xl: 24, xxl: 32, item: 8, section: 16, contentPadding: 12)
    public static let comfortable = Self(xxs: 4, xs: 6, sm: 10, md: 16, lg: 20, xl: 28, xxl: 40, item: 10, section: 20, contentPadding: 16)

    // --- [VALUES]

    public let xxs: CGFloat
    public let xs: CGFloat
    public let sm: CGFloat
    public let md: CGFloat
    public let lg: CGFloat
    public let xl: CGFloat
    public let xxl: CGFloat
    public let item: CGFloat
    public let section: CGFloat
    public let contentPadding: CGFloat

    public init(xxs: CGFloat, xs: CGFloat, sm: CGFloat, md: CGFloat, lg: CGFloat, xl: CGFloat, xxl: CGFloat, item: CGFloat, section: CGFloat, contentPadding: CGFloat) {
        self.xxs = sanitizedMetric(xxs, fallback: 2)
        self.xs = sanitizedMetric(xs, fallback: 4)
        self.sm = sanitizedMetric(sm, fallback: 8)
        self.md = sanitizedMetric(md, fallback: 12)
        self.lg = sanitizedMetric(lg, fallback: 16)
        self.xl = sanitizedMetric(xl, fallback: 24)
        self.xxl = sanitizedMetric(xxl, fallback: 32)
        self.item = sanitizedMetric(item, fallback: 8)
        self.section = sanitizedMetric(section, fallback: 16)
        self.contentPadding = sanitizedMetric(contentPadding, fallback: 12)
    }

    public func with(item: CGFloat? = nil, contentPadding: CGFloat? = nil) -> Self {
        switch (item, contentPadding) {
        case (nil, nil): self
        default: Self(xxs: xxs, xs: xs, sm: sm, md: md, lg: lg, xl: xl, xxl: xxl, item: item ?? self.item, section: section, contentPadding: contentPadding ?? self.contentPadding)
        }
    }
}

public struct CornerRadii: Codable, Hashable, Sendable {
    // --- [PRESETS]

    public static let compact = Self(control: 5, card: 8, panel: 10, sheet: 14, pill: 999)
    public static let regular = Self(control: 6, card: 10, panel: 14, sheet: 18, pill: 999)
    public static let comfortable = Self(control: 8, card: 12, panel: 16, sheet: 22, pill: 999)

    // --- [VALUES]

    public let control: CGFloat
    public let card: CGFloat
    public let panel: CGFloat
    public let sheet: CGFloat
    public let pill: CGFloat

    public init(control: CGFloat, card: CGFloat, panel: CGFloat, sheet: CGFloat, pill: CGFloat) {
        self.control = sanitizedMetric(control, fallback: 6)
        self.card = sanitizedMetric(card, fallback: 10)
        self.panel = sanitizedMetric(panel, fallback: 14)
        self.sheet = sanitizedMetric(sheet, fallback: 18)
        self.pill = sanitizedMetric(pill, fallback: 999)
    }

    public func value(for tier: SurfaceRadiusTier) -> CGFloat {
        switch tier {
        case .control: control
        case .card: card
        case .panel: panel
        case .sheet: sheet
        case .pill: pill
        }
    }

    public func with(fixedRadius: CGFloat?) -> Self {
        switch fixedRadius {
        case let radius? where isValidMetric(radius): Self(control: radius, card: radius, panel: radius, sheet: sheet, pill: pill)
        default: self
        }
    }
}

public struct ControlMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var focusRingWidth: CGFloat
    public var increasedContrastFocusRingWidth: CGFloat
    public var validationBorderMultiplier: CGFloat
    public var disabledOpacity: Double
    public var inactiveOpacity: Double
    public var subtleOpacity: Double
    public var dimmedOpacity: Double
    public var pressScaleFactor: CGFloat
    public var dirtyIndicatorSize: CGFloat
    public var fieldVerticalInset: CGFloat
    public var pageIndicatorActiveDiameter: CGFloat
    public var pageIndicatorInactiveDiameter: CGFloat
    public var pageIndicatorClippedDiameter: CGFloat
    public var pageIndicatorHitTarget: CGFloat
    public var togglePillFontScale: CGFloat

    public init(
        focusRingWidth: CGFloat = 2, increasedContrastFocusRingWidth: CGFloat = 3, validationBorderMultiplier: CGFloat = 1.5, disabledOpacity: Double = 0.45, inactiveOpacity: Double = 0.65,
        subtleOpacity: Double = 0.15, dimmedOpacity: Double = 0.35, pressScaleFactor: CGFloat = 0.98, dirtyIndicatorSize: CGFloat = 6, fieldVerticalInset: CGFloat = 6,
        pageIndicatorActiveDiameter: CGFloat = 9, pageIndicatorInactiveDiameter: CGFloat = 7, pageIndicatorClippedDiameter: CGFloat = 4, pageIndicatorHitTarget: CGFloat = 22,
        togglePillFontScale: CGFloat = 1
    ) {
        self.focusRingWidth = sanitizedMetric(focusRingWidth, fallback: 2)
        self.increasedContrastFocusRingWidth = sanitizedMetric(increasedContrastFocusRingWidth, fallback: 3)
        self.validationBorderMultiplier = sanitizedMetric(validationBorderMultiplier, fallback: 1.5)
        self.disabledOpacity = sanitizedUnit(disabledOpacity, fallback: 0.45)
        self.inactiveOpacity = sanitizedUnit(inactiveOpacity, fallback: 0.65)
        self.subtleOpacity = sanitizedUnit(subtleOpacity, fallback: 0.15)
        self.dimmedOpacity = sanitizedUnit(dimmedOpacity, fallback: 0.35)
        self.pressScaleFactor = pressScaleFactor.isFinite && pressScaleFactor > 0 ? pressScaleFactor : 0.98
        self.dirtyIndicatorSize = sanitizedMetric(dirtyIndicatorSize, fallback: 6)
        self.fieldVerticalInset = sanitizedMetric(fieldVerticalInset, fallback: 6)
        self.pageIndicatorActiveDiameter = sanitizedMetric(pageIndicatorActiveDiameter, fallback: 9)
        self.pageIndicatorInactiveDiameter = sanitizedMetric(pageIndicatorInactiveDiameter, fallback: 7)
        self.pageIndicatorClippedDiameter = sanitizedMetric(pageIndicatorClippedDiameter, fallback: 4)
        self.pageIndicatorHitTarget = sanitizedMetric(pageIndicatorHitTarget, fallback: 22)
        self.togglePillFontScale = togglePillFontScale.isFinite && togglePillFontScale > 0 ? togglePillFontScale : 1
    }

    public func focusRingWidth(for contrast: ColorSchemeContrast) -> CGFloat { contrast == .increased ? increasedContrastFocusRingWidth : focusRingWidth }
}

public struct PanelMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var fallbackWidth: CGFloat
    public var fallbackHeight: CGFloat
    public var popoverMinWidth: CGFloat
    public var popoverDefaultWidth: CGFloat
    public var contextMenuVerticalOffset: CGFloat
    public var dialogMinWidth: CGFloat
    public var dialogMaxWidth: CGFloat
    public var promptMinWidth: CGFloat
    public var promptMaxWidth: CGFloat
    public var choiceMinWidth: CGFloat
    public var choiceMaxWidth: CGFloat
    public var choiceMaxHeight: CGFloat
    public var drawerGripLength: CGFloat
    public var drawerGripThickness: CGFloat
    public var drawerGripDepth: CGFloat
    public var drawerDismissVelocity: CGFloat
    public var sidebarDefaultWidth: CGFloat
    public var commandPaletteMaxWidth: CGFloat
    public var commandPaletteMaxHeight: CGFloat

    public var fallbackSize: CGSize { CGSize(width: fallbackWidth, height: fallbackHeight) }
    public var dialogWidthRange: ClosedRange<CGFloat> { dialogMinWidth...max(dialogMinWidth, dialogMaxWidth) }
    public var promptWidthRange: ClosedRange<CGFloat> { promptMinWidth...max(promptMinWidth, promptMaxWidth) }
    public var choiceWidthRange: ClosedRange<CGFloat> { choiceMinWidth...max(choiceMinWidth, choiceMaxWidth) }

    public init(
        fallbackWidth: CGFloat = 320, fallbackHeight: CGFloat = 240, popoverMinWidth: CGFloat = 220, popoverDefaultWidth: CGFloat = 320, contextMenuVerticalOffset: CGFloat = 4,
        dialogMinWidth: CGFloat = 280, dialogMaxWidth: CGFloat = 420, promptMinWidth: CGFloat = 300, promptMaxWidth: CGFloat = 440, choiceMinWidth: CGFloat = 280, choiceMaxWidth: CGFloat = 460,
        choiceMaxHeight: CGFloat = 320, drawerGripLength: CGFloat = 28, drawerGripThickness: CGFloat = 4, drawerGripDepth: CGFloat = 24, drawerDismissVelocity: CGFloat = 320,
        sidebarDefaultWidth: CGFloat = 220, commandPaletteMaxWidth: CGFloat = 560, commandPaletteMaxHeight: CGFloat = 360
    ) {
        self.fallbackWidth = sanitizedMetric(fallbackWidth, fallback: 320)
        self.fallbackHeight = sanitizedMetric(fallbackHeight, fallback: 240)
        self.popoverMinWidth = sanitizedMetric(popoverMinWidth, fallback: 220)
        self.popoverDefaultWidth = sanitizedMetric(popoverDefaultWidth, fallback: 320)
        self.contextMenuVerticalOffset = sanitizedMetric(contextMenuVerticalOffset, fallback: 4)
        self.dialogMinWidth = sanitizedMetric(dialogMinWidth, fallback: 280)
        self.dialogMaxWidth = sanitizedMetric(dialogMaxWidth, fallback: 420)
        self.promptMinWidth = sanitizedMetric(promptMinWidth, fallback: 300)
        self.promptMaxWidth = sanitizedMetric(promptMaxWidth, fallback: 440)
        self.choiceMinWidth = sanitizedMetric(choiceMinWidth, fallback: 280)
        self.choiceMaxWidth = sanitizedMetric(choiceMaxWidth, fallback: 460)
        self.choiceMaxHeight = sanitizedMetric(choiceMaxHeight, fallback: 320)
        self.drawerGripLength = sanitizedMetric(drawerGripLength, fallback: 28)
        self.drawerGripThickness = sanitizedMetric(drawerGripThickness, fallback: 4)
        self.drawerGripDepth = sanitizedMetric(drawerGripDepth, fallback: 24)
        self.drawerDismissVelocity = sanitizedMetric(drawerDismissVelocity, fallback: 320)
        self.sidebarDefaultWidth = sanitizedMetric(sidebarDefaultWidth, fallback: 220)
        self.commandPaletteMaxWidth = sanitizedMetric(commandPaletteMaxWidth, fallback: 560)
        self.commandPaletteMaxHeight = sanitizedMetric(commandPaletteMaxHeight, fallback: 360)
    }
}

public struct Elevation: Codable, Hashable, Sendable {
    public enum Level: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case flat
        case raised
        case floating
        case overlay
        case modal

        public var spec: (radius: CGFloat, yOffset: CGFloat, opacity: Double) {
            switch self {
            case .flat: (0, 0, 0)
            case .raised: (4, 1, 0.08)
            case .floating: (12, 4, 0.14)
            case .overlay: (20, 8, 0.20)
            case .modal: (32, 14, 0.28)
            }
        }
    }

    public static let standard = Self()

    public let baseLevel: Level
    public let shadowScale: CGFloat

    public init(baseLevel: Level = .floating, shadowScale: CGFloat = 1.0) {
        self.baseLevel = baseLevel
        self.shadowScale = sanitizedMetric(shadowScale, fallback: 1.0)
    }

    public func metrics(for level: Level? = nil) -> (radius: CGFloat, yOffset: CGFloat, opacity: Double) {
        let base = (level ?? baseLevel).spec
        return (base.radius * shadowScale, base.yOffset * shadowScale, base.opacity)
    }
}

public struct MetricsOverride: Codable, Hashable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case density
        case itemSpacing
        case contentPadding
        case cornerRadius
    }

    public internal(set) var density: Density?
    public internal(set) var itemSpacing: CGFloat? { didSet { itemSpacing = itemSpacing.map(isValidMetric) == false ? oldValue : itemSpacing } }
    public internal(set) var contentPadding: CGFloat? { didSet { contentPadding = contentPadding.map(isValidMetric) == false ? oldValue : contentPadding } }
    public internal(set) var cornerRadius: CGFloat? { didSet { cornerRadius = cornerRadius.map(isValidMetric) == false ? oldValue : cornerRadius } }

    public init(density: Density? = nil, itemSpacing: CGFloat? = nil, contentPadding: CGFloat? = nil, cornerRadius: CGFloat? = nil) {
        self.density = density
        self.itemSpacing = itemSpacing.flatMap { value in isValidMetric(value) ? value : nil }
        self.contentPadding = contentPadding.flatMap { value in isValidMetric(value) ? value : nil }
        self.cornerRadius = cornerRadius.flatMap { value in isValidMetric(value) ? value : nil }
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            try decoder.rejectUnknownKeys(CodingKeys.self)
            let fields = try decoder.container(keyedBy: CodingKeys.self)

            let decodeMetric = { (key: CodingKeys) throws(DecodingError) -> CGFloat? in
                switch try DecodingError.converting(at: fields.codingPath + [key], { try fields.decodeIfPresent(CGFloat.self, forKey: key) }) {
                case nil: nil
                case let value? where isValidMetric(value): value
                default: throw DecodingError.dataCorruptedError(forKey: key, in: fields, debugDescription: "Metric must be finite and nonnegative.")
                }
            }
            return Self(
                density: try fields.decodeIfPresent(Density.self, forKey: .density), itemSpacing: try decodeMetric(.itemSpacing), contentPadding: try decodeMetric(.contentPadding),
                cornerRadius: try decodeMetric(.cornerRadius))
        }
    }

    public func merging(over inherited: Self?) -> Self {
        Self(
            density: density ?? inherited?.density, itemSpacing: itemSpacing ?? inherited?.itemSpacing, contentPadding: contentPadding ?? inherited?.contentPadding,
            cornerRadius: cornerRadius ?? inherited?.cornerRadius)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func hairlineStrokeWidth(pixelLength: CGFloat, contrast: ColorSchemeContrast, multiplier: CGFloat = 1.0) -> CGFloat {
    let base = pixelLength.isFinite && pixelLength > 0 ? pixelLength : 1.0
    let factor: CGFloat = contrast == .increased ? 2.0 : 1.0
    return base * factor * (multiplier.isFinite && multiplier > 0 ? multiplier : 1.0)
}

private func isValidMetric(_ value: CGFloat) -> Bool { value.isFinite && value >= 0 }

private func sanitizedMetric(_ value: CGFloat, fallback: CGFloat) -> CGFloat { isValidMetric(value) ? value : fallback }

private func sanitizedUnit(_ value: Double, fallback: Double) -> Double { value.isFinite ? min(max(value, 0), 1) : fallback }

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var containerCornerRadii: RectangleCornerRadii = RectangleCornerRadii()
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
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.colorSchemeContrast) private var contrast

    let widthMultiplier: CGFloat
    let stroke: (CGFloat) -> Border

    func body(content: Content) -> some View {
        content.overlay {
            let width = widthMultiplier > 0 ? hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast, multiplier: widthMultiplier) : nil
            width.map { stroke($0).allowsHitTesting(false).accessibilityHidden(true) }
        }
    }
}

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
