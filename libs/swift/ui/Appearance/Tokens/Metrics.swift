public import CoreFoundation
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

    public init(
        xxs: CGFloat,
        xs: CGFloat,
        sm: CGFloat,
        md: CGFloat,
        lg: CGFloat,
        xl: CGFloat,
        xxl: CGFloat,
        item: CGFloat,
        section: CGFloat,
        contentPadding: CGFloat,
    ) {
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
        Self(
            xxs: xxs,
            xs: xs,
            sm: sm,
            md: md,
            lg: lg,
            xl: xl,
            xxl: xxl,
            item: item ?? self.item,
            section: section,
            contentPadding: contentPadding ?? self.contentPadding,
        )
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

    public func concentricShape(tier: SurfaceRadiusTier? = nil) -> ConcentricRectangle {
        ConcentricRectangle(corners: tier.map { selected in .fixed(value(for: selected)) } ?? .concentric)
    }

    public func with(fixedRadius: CGFloat?) -> Self {
        guard let fixedRadius, isValidMetric(fixedRadius) else { return self }
        return Self(control: fixedRadius, card: fixedRadius, panel: fixedRadius, sheet: sheet, pill: pill)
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

    public func metrics(for level: Level) -> (radius: CGFloat, yOffset: CGFloat, opacity: Double) {
        let base = level.spec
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

    public let density: Density?
    public let itemSpacing: CGFloat?
    public let contentPadding: CGFloat?
    public let cornerRadius: CGFloat?

    public init(
        density: Density? = nil,
        itemSpacing: CGFloat? = nil,
        contentPadding: CGFloat? = nil,
        cornerRadius: CGFloat? = nil,
    ) {
        self.density = density
        self.itemSpacing = itemSpacing.flatMap { value in isValidMetric(value) ? value : nil }
        self.contentPadding = contentPadding.flatMap { value in isValidMetric(value) ? value : nil }
        self.cornerRadius = cornerRadius.flatMap { value in isValidMetric(value) ? value : nil }
    }

    public init(from decoder: any Decoder) throws {
        try decoder.rejectUnknownKeys(CodingKeys.self)
        let fields = try decoder.container(keyedBy: CodingKeys.self)

        func decodeMetric(_ key: CodingKeys) throws -> CGFloat? {
            let value = try fields.decodeIfPresent(CGFloat.self, forKey: key)
            guard value.map(isValidMetric) ?? true else {
                throw DecodingError.dataCorruptedError(
                    forKey: key,
                    in: fields,
                    debugDescription: "Metric must be finite and nonnegative.",
                )
            }
            return value
        }

        self.init(
            density: try fields.decodeIfPresent(Density.self, forKey: .density),
            itemSpacing: try decodeMetric(.itemSpacing),
            contentPadding: try decodeMetric(.contentPadding),
            cornerRadius: try decodeMetric(.cornerRadius),
        )
    }

    public func merging(over inherited: Self?) -> Self {
        Self(
            density: density ?? inherited?.density,
            itemSpacing: itemSpacing ?? inherited?.itemSpacing,
            contentPadding: contentPadding ?? inherited?.contentPadding,
            cornerRadius: cornerRadius ?? inherited?.cornerRadius,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func hairlineStrokeWidth(pixelLength: CGFloat, contrast: ColorSchemeContrast, multiplier: CGFloat = 1.0) -> CGFloat {
    let base = pixelLength.isFinite && pixelLength > 0 ? pixelLength : 1.0
    let factor: CGFloat = contrast == .increased ? 2.0 : 1.0
    return base * factor * (multiplier.isFinite && multiplier > 0 ? multiplier : 1.0)
}

private func isValidMetric(_ value: CGFloat) -> Bool {
    value.isFinite && value >= 0
}

private func sanitizedMetric(_ value: CGFloat, fallback: CGFloat) -> CGFloat {
    isValidMetric(value) ? value : fallback
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct HairlineBorderModifier<BorderStyle: ShapeStyle, BorderShape: Shape>: ViewModifier {
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.colorSchemeContrast) private var contrast

    let style: BorderStyle
    let shape: BorderShape
    let widthMultiplier: CGFloat

    func body(content: Content) -> some View {
        content.overlay {
            if widthMultiplier > 0 {
                shape.stroke(style, lineWidth: hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast, multiplier: widthMultiplier))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct InsettableHairlineBorderModifier<BorderStyle: ShapeStyle, BorderShape: InsettableShape>: ViewModifier {
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.colorSchemeContrast) private var contrast

    let style: BorderStyle
    let shape: BorderShape
    let widthMultiplier: CGFloat

    func body(content: Content) -> some View {
        content.overlay {
            if widthMultiplier > 0 {
                shape.strokeBorder(style, lineWidth: hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast, multiplier: widthMultiplier))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

extension View {
    public func hairlineBorder(
        _ style: some ShapeStyle,
        in shape: some InsettableShape,
        widthMultiplier: CGFloat = 1.0,
    ) -> some View {
        modifier(InsettableHairlineBorderModifier(style: style, shape: shape, widthMultiplier: widthMultiplier))
    }

    public func hairlineBorder(
        _ style: some ShapeStyle,
        in shape: some Shape = ConcentricRectangle(),
        widthMultiplier: CGFloat = 1.0,
    ) -> some View {
        modifier(HairlineBorderModifier(style: style, shape: shape, widthMultiplier: widthMultiplier))
    }
}
