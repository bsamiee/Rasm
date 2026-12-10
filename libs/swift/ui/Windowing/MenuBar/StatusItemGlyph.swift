public import AppKit
public import OrderedCollections

// --- [MODELS] --------------------------------------------------------------------------

public struct StatusItemGlyphBadge: Hashable, Sendable {
    public let text: String?
    public let isDotOnly: Bool

    public init(text: String? = nil, isDotOnly: Bool = false) {
        self.text = text
        self.isDotOnly = isDotOnly
    }
}

public struct StatusItemStackedLines: Hashable, Sendable {
    public let top: String
    public let bottom: String

    public init(top: String, bottom: String) {
        self.top = top
        self.bottom = bottom
    }
}

private enum StatusItemGlyphMetrics {
    static let defaultPointSize = CGSize(width: 22, height: 18)
    static let minimumDimension: CGFloat = 4
    static let maxSparklineColumns = 18
    static let defaultPixelScale: CGFloat = 2
    static let sparklineFillRatio: CGFloat = 0.65
    static let sparklineCornerRadius: CGFloat = 0.5
    static let symbolInset: CGFloat = 2
    static let sparklineHorizontalInset: CGFloat = 1
    static let sparklineVerticalInset: CGFloat = 2
    static let statusDotDiameter: CGFloat = 5
    static let stackedFontSize: CGFloat = 8.5
    static let dotBadgeSize = CGSize(width: 6, height: 6)
    static let pillBadgeSize = CGSize(width: 11, height: 9)
    static let badgeFontSize: CGFloat = 7
    static let haloExpansion: CGFloat = 2
    static let haloInset: CGFloat = 1
}

public struct StatusItemGlyphSpec: Hashable, Sendable {
    public static let defaultPointSize = StatusItemGlyphMetrics.defaultPointSize

    public let pointWidth: CGFloat
    public let pointHeight: CGFloat
    public let symbolName: String?
    public let badge: StatusItemGlyphBadge?
    public let hasStatusDot: Bool
    public let stackedLines: StatusItemStackedLines?
    public let sparklineValues: [Double]
    public let isTemplate: Bool

    public var pointSize: CGSize {
        CGSize(width: pointWidth, height: pointHeight)
    }

    public init(
        pointSize: CGSize = defaultPointSize,
        symbolName: String? = nil,
        badge: StatusItemGlyphBadge? = nil,
        hasStatusDot: Bool = false,
        stackedLines: StatusItemStackedLines? = nil,
        sparklineValues: [Double] = [],
        isTemplate: Bool = true,
    ) {
        self.pointWidth = max(StatusItemGlyphMetrics.minimumDimension, pointSize.width)
        self.pointHeight = max(StatusItemGlyphMetrics.minimumDimension, pointSize.height)
        self.symbolName = symbolName
        self.badge = badge
        self.hasStatusDot = hasStatusDot
        self.stackedLines = stackedLines
        self.sparklineValues = sparklineValues.prefix(StatusItemGlyphMetrics.maxSparklineColumns).map(StatusItemPixelGrid.normalizedSample)
        self.isTemplate = isTemplate
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class StatusItemGlyphRenderer {
    public static let maximumCacheCount = 64

    public private(set) var cache: OrderedDictionary<StatusItemGlyphSpec, NSImage> = [:]

    public init() {}

    public func image(for spec: StatusItemGlyphSpec) -> NSImage {
        if let existing = cache.removeValue(forKey: spec) {
            cache[spec] = existing
            return existing
        }
        let rendered = render(spec)
        if cache.count >= Self.maximumCacheCount {
            cache.removeFirst()
        }
        cache[spec] = rendered
        return rendered
    }

    public func clearCache() {
        cache.removeAll()
    }

    private func render(_ spec: StatusItemGlyphSpec) -> NSImage {
        let size = spec.pointSize
        let image = NSImage(size: size, flipped: false) { bounds in
            Self.draw(spec, in: bounds)
            return true
        }
        image.isTemplate = spec.isTemplate
        return image
    }

    private static func draw(_ spec: StatusItemGlyphSpec, in bounds: CGRect) {
        if let symbolName = spec.symbolName,
            let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        {
            let symbolRect = StatusItemPixelGrid.snapRect(
                bounds.insetBy(dx: StatusItemGlyphMetrics.symbolInset, dy: StatusItemGlyphMetrics.symbolInset)
            )
            symbol.draw(in: symbolRect)
        }

        if !spec.sparklineValues.isEmpty {
            let area = StatusItemPixelGrid.snapRect(
                bounds.insetBy(dx: StatusItemGlyphMetrics.sparklineHorizontalInset, dy: StatusItemGlyphMetrics.sparklineVerticalInset)
            )
            NSColor.labelColor.setFill()
            for column in StatusItemPixelGrid.sparklineColumnRects(values: spec.sparklineValues, in: area) {
                NSBezierPath(
                    roundedRect: column,
                    xRadius: StatusItemGlyphMetrics.sparklineCornerRadius,
                    yRadius: StatusItemGlyphMetrics.sparklineCornerRadius,
                ).fill()
            }
        }

        if let stacked = spec.stackedLines {
            drawStackedText(stacked, in: bounds)
        }

        if spec.hasStatusDot {
            let dotSize = StatusItemGlyphMetrics.statusDotDiameter
            let expansion = StatusItemGlyphMetrics.haloExpansion
            let halo = StatusItemPixelGrid.snapRect(
                CGRect(x: bounds.maxX - dotSize - expansion, y: bounds.minY, width: dotSize + expansion, height: dotSize + expansion)
            )
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: halo).fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.labelColor.setFill()
            let dot = StatusItemPixelGrid.snapRect(
                CGRect(
                    x: halo.minX + StatusItemGlyphMetrics.haloInset,
                    y: halo.minY + StatusItemGlyphMetrics.haloInset,
                    width: dotSize,
                    height: dotSize,
                )
            )
            NSBezierPath(ovalIn: dot).fill()
        }

        if let badge = spec.badge {
            drawBadge(badge, in: bounds)
        }
    }

    private static func drawStackedText(_ stacked: StatusItemStackedLines, in bounds: CGRect) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: StatusItemGlyphMetrics.stackedFontSize, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ]
        let topRect = StatusItemPixelGrid.snapRect(CGRect(x: bounds.minX, y: bounds.midY, width: bounds.width, height: bounds.height * 0.5))
        let bottomRect = StatusItemPixelGrid.snapRect(CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height * 0.5))
        NSString(string: stacked.top).draw(in: topRect, withAttributes: attributes)
        NSString(string: stacked.bottom).draw(in: bottomRect, withAttributes: attributes)
    }

    private static func drawBadge(_ badge: StatusItemGlyphBadge, in bounds: CGRect) {
        let badgeSize = badge.isDotOnly ? StatusItemGlyphMetrics.dotBadgeSize : StatusItemGlyphMetrics.pillBadgeSize
        let expansion = StatusItemGlyphMetrics.haloExpansion
        let haloRect = StatusItemPixelGrid.snapRect(
            CGRect(
                x: bounds.maxX - badgeSize.width - expansion,
                y: bounds.maxY - badgeSize.height - expansion,
                width: badgeSize.width + expansion,
                height: badgeSize.height + expansion,
            )
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .clear
        NSBezierPath(roundedRect: haloRect, xRadius: haloRect.height * 0.5, yRadius: haloRect.height * 0.5).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.labelColor.setFill()
        let badgeRect = haloRect.insetBy(dx: StatusItemGlyphMetrics.haloInset, dy: StatusItemGlyphMetrics.haloInset)
        NSBezierPath(roundedRect: badgeRect, xRadius: badgeRect.height * 0.5, yRadius: badgeRect.height * 0.5).fill()

        guard !badge.isDotOnly, let text = badge.text, !text.isEmpty else { return }
        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: StatusItemGlyphMetrics.badgeFontSize, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let measured = NSString(string: text).size(withAttributes: labelAttributes)
        let origin = CGPoint(
            x: StatusItemPixelGrid.snap(badgeRect.midX - measured.width * 0.5),
            y: StatusItemPixelGrid.snap(badgeRect.midY - measured.height * 0.5),
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSString(string: text).draw(at: origin, withAttributes: labelAttributes)
        NSGraphicsContext.restoreGraphicsState()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum StatusItemPixelGrid: Sendable {
    public static let defaultScale: CGFloat = StatusItemGlyphMetrics.defaultPixelScale

    public static func snap(_ value: CGFloat, scale: CGFloat = defaultScale) -> CGFloat {
        let factor = max(1, scale.rounded())
        return (value * factor).rounded() / factor
    }

    public static func snapRect(_ rect: CGRect, scale: CGFloat = defaultScale) -> CGRect {
        let factor = max(1, scale.rounded())
        return CGRect(
            x: snap(rect.minX, scale: factor),
            y: snap(rect.minY, scale: factor),
            width: max(1 / factor, snap(rect.width, scale: factor)),
            height: max(1 / factor, snap(rect.height, scale: factor)),
        )
    }

    public static func sparklineColumnRects(
        values: [Double],
        in bounds: CGRect,
        scale: CGFloat = defaultScale,
    ) -> [CGRect] {
        let capped = Array(values.prefix(StatusItemGlyphMetrics.maxSparklineColumns))
        guard !capped.isEmpty, bounds.width > 0, bounds.height > 0 else { return [] }
        let slotWidth = bounds.width / CGFloat(capped.count)
        let barWidth = max(1, snap(slotWidth * StatusItemGlyphMetrics.sparklineFillRatio, scale: scale))
        return capped.enumerated().map { index, rawSample in
            let sample = normalizedSample(rawSample)
            let height = max(1, snap(bounds.height * CGFloat(sample), scale: scale))
            let x = snap(bounds.minX + CGFloat(index) * slotWidth + (slotWidth - barWidth) * 0.5, scale: scale)
            return CGRect(x: x, y: bounds.minY, width: barWidth, height: height)
        }
    }

    fileprivate static func normalizedSample(_ rawSample: Double) -> Double {
        rawSample.isFinite ? min(max(rawSample, 0), 1) : 0
    }
}
