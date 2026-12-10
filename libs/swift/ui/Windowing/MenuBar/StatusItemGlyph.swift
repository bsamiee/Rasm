public import AppKit
private import AVFoundation
public import OrderedCollections

// --- [MODELS] --------------------------------------------------------------------------

public enum StatusItemGlyphBadge: Hashable, Sendable {
    case dot
    case pill(String)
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

    public func image(baseImage: NSImage, spec: StatusItemGlyphSpec, inset: CGFloat = 1) -> NSImage {
        render(spec, baseImage: baseImage, inset: inset)
    }

    public func clearCache() {
        cache.removeAll()
    }

    private func render(
        _ spec: StatusItemGlyphSpec,
        baseImage: NSImage? = nil,
        inset: CGFloat = StatusItemGlyphMetrics.symbolInset,
    ) -> NSImage {
        let image = NSImage(size: spec.pointSize, flipped: false) { bounds in
            Self.draw(spec, baseImage: baseImage, inset: inset, in: bounds)
            return true
        }
        image.isTemplate = spec.isTemplate
        return image
    }

    private static func draw(_ spec: StatusItemGlyphSpec, baseImage: NSImage?, inset: CGFloat, in bounds: CGRect) {
        let ink = spec.isTemplate ? NSColor.black : NSColor.labelColor
        let base = baseImage ?? spec.symbolName.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        let resolvedInset = min(max(0, inset), min(bounds.width, bounds.height) * 0.5)
        let baseArea = bounds.insetBy(dx: resolvedInset, dy: resolvedInset)
        if let base, !baseArea.isEmpty, base.size.width > 0, base.size.height > 0 {
            let baseRect = AVMakeRect(aspectRatio: base.size, insideRect: baseArea)
                .pixelAligned(scale: StatusItemPixelGrid.defaultScale)
            base.draw(in: baseRect, from: .zero, operation: .sourceOver, fraction: 1)
        }

        if !spec.sparklineValues.isEmpty {
            let area = StatusItemPixelGrid.snapRect(
                bounds.insetBy(dx: StatusItemGlyphMetrics.sparklineHorizontalInset, dy: StatusItemGlyphMetrics.sparklineVerticalInset)
            )
            ink.setFill()
            for column in StatusItemPixelGrid.sparklineColumnRects(values: spec.sparklineValues, in: area) {
                NSBezierPath(
                    roundedRect: column,
                    xRadius: StatusItemGlyphMetrics.sparklineCornerRadius,
                    yRadius: StatusItemGlyphMetrics.sparklineCornerRadius,
                ).fill()
            }
        }

        if let stacked = spec.stackedLines {
            drawStackedText(stacked, ink: ink, in: bounds)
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
            ink.setFill()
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
            drawBadge(badge, ink: ink, in: bounds)
        }
    }

    private static func drawStackedText(_ stacked: StatusItemStackedLines, ink: NSColor, in bounds: CGRect) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: StatusItemGlyphMetrics.stackedFontSize, weight: .semibold)
        let lineHeight = font.ascender - font.descender + font.leading
        let rowHeight = bounds.height * 0.5
        let textSize = CGSize(width: bounds.width, height: lineHeight)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: ink,
        ]
        for (value, centerY) in [(stacked.top, bounds.midY + rowHeight * 0.5), (stacked.bottom, bounds.midY - rowHeight * 0.5)] {
            let text = NSString(string: value)
            let measured = text.boundingRect(with: textSize, options: .usesDeviceMetrics, attributes: attributes, context: nil)
            let origin = CGPoint(x: bounds.midX - measured.midX, y: centerY - measured.midY)
                .pixelAligned(scale: StatusItemPixelGrid.defaultScale)
            let rect = CGRect(origin: origin, size: textSize)
            text.draw(with: rect, options: .usesDeviceMetrics, attributes: attributes, context: nil)
        }
    }

    private static func drawBadge(_ badge: StatusItemGlyphBadge, ink: NSColor, in bounds: CGRect) {
        let badgeSize =
            switch badge {
                case .dot: StatusItemGlyphMetrics.dotBadgeSize
                case .pill: StatusItemGlyphMetrics.pillBadgeSize
            }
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
        ink.setFill()
        let badgeRect = haloRect.insetBy(dx: StatusItemGlyphMetrics.haloInset, dy: StatusItemGlyphMetrics.haloInset)
        NSBezierPath(roundedRect: badgeRect, xRadius: badgeRect.height * 0.5, yRadius: badgeRect.height * 0.5).fill()

        guard case .pill(let text) = badge, !text.isEmpty else { return }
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
        value.pixelAligned(scale: max(1, scale.rounded()))
    }

    public static func snapRect(_ rect: CGRect, scale: CGFloat = defaultScale) -> CGRect {
        let factor = max(1, scale.rounded())
        let aligned = rect.pixelAligned(scale: factor)
        return CGRect(
            x: aligned.minX,
            y: aligned.minY,
            width: max(1 / factor, aligned.width),
            height: max(1 / factor, aligned.height),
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
        return capped.enumerated().map { index, sample in
            let height = max(1, snap(bounds.height * CGFloat(normalizedSample(sample)), scale: scale))
            let x = snap(bounds.minX + CGFloat(index) * slotWidth + (slotWidth - barWidth) * 0.5, scale: scale)
            return CGRect(x: x, y: bounds.minY, width: barWidth, height: height)
        }
    }

    fileprivate static func normalizedSample(_ sample: Double) -> Double {
        sample.isFinite ? min(max(sample, 0), 1) : 0
    }
}
