private import AVFoundation
public import AppKit
internal import Containers
internal import CoreText
internal import Desktop
public import DeveloperToolsSupport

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
    static let minimumColumnWidth: CGFloat = 2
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
    static let haloInset: CGFloat = 1
}

public struct StatusItemGlyphSpec: Hashable, Sendable {
    public let pointWidth: CGFloat
    public let pointHeight: CGFloat
    public let symbol: SystemSymbol?
    public let resource: ImageResource?
    public let baseImage: NSImage?
    public let badge: StatusItemGlyphBadge?
    public let hasStatusDot: Bool
    public let stackedLines: StatusItemStackedLines?
    public let sparklineValues: [Double]
    public let isTemplate: Bool
    fileprivate let usesDefaultSize: Bool

    public var pointSize: CGSize { CGSize(width: pointWidth, height: pointHeight) }
    public var symbolName: String? { symbol?.name }

    public init(
        pointSize: CGSize? = nil, symbolName: String? = nil, symbol: SystemSymbol? = nil, resource: ImageResource? = nil, baseImage: NSImage? = nil, badge: StatusItemGlyphBadge? = nil,
        hasStatusDot: Bool = false, stackedLines: StatusItemStackedLines? = nil, sparklineValues: [Double] = [], isTemplate: Bool = true
    ) {
        let proposedSize = pointSize ?? StatusItemGlyphMetrics.defaultPointSize
        self.pointWidth = proposedSize.width.isFinite ? max(StatusItemGlyphMetrics.minimumDimension, proposedSize.width) : StatusItemGlyphMetrics.defaultPointSize.width
        self.pointHeight = proposedSize.height.isFinite ? max(StatusItemGlyphMetrics.minimumDimension, proposedSize.height) : StatusItemGlyphMetrics.defaultPointSize.height
        self.symbol = symbol ?? symbolName.map { SystemSymbol($0) }
        self.resource = resource
        self.baseImage = baseImage
        self.badge = badge
        self.hasStatusDot = hasStatusDot
        self.stackedLines = stackedLines
        self.sparklineValues = sparklineValues.map(StatusItemPixelGrid.normalizedSample)
        self.isTemplate = isTemplate
        usesDefaultSize = pointSize == nil
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor package final class StatusItemGlyphRenderer {
    public static let maximumCacheCount = 64

    private(set) var cache = BoundedCache<StatusItemGlyphSpec, NSImage>(capacity: StatusItemGlyphRenderer.maximumCacheCount)

    public init() {}

    public func image(for spec: StatusItemGlyphSpec, barHeight: CGFloat? = nil) -> NSImage {
        let thickness = barHeight ?? spec.pointHeight
        let size = spec.usesDefaultSize && thickness > 0 && thickness < spec.pointHeight ? CGSize(width: spec.pointWidth * (thickness / spec.pointHeight), height: thickness) : spec.pointSize
        return switch (spec.baseImage, cache.touch(spec)) {
        case (let artwork?, _): render(spec, at: size, baseImage: artwork)
        case (nil, let image?) where image.size == size: image
        case (nil, _):
            {
                let rendered = render(spec, at: size)
                cache[spec] = rendered
                return rendered
            }()
        }
    }

    public func image(baseImage: NSImage, spec: StatusItemGlyphSpec, inset: CGFloat = 1) -> NSImage { render(spec, at: spec.pointSize, baseImage: baseImage, inset: inset) }

    public func clearCache() { cache.removeAll() }

    private func render(_ spec: StatusItemGlyphSpec, at size: CGSize, baseImage: NSImage? = nil, inset: CGFloat = StatusItemGlyphMetrics.symbolInset) -> NSImage {
        let asset = spec.symbol?.fallback ?? spec.resource
        let supplied = baseImage.flatMap { $0.copy() as? NSImage } ?? spec.symbol?.image
        let base = supplied ?? asset.map(NSImage.init(resource:)) ?? spec.symbol.flatMap { _ in NSImage(systemSymbolName: "questionmark.square.dashed", accessibilityDescription: nil) }
        let image = NSImage(size: size, flipped: false) { bounds in
            Self.draw(base: base, spec: spec, inset: inset, in: bounds)
            return true
        }
        image.isTemplate = spec.isTemplate
        image.cacheMode = .never
        return image
    }

    private nonisolated static func draw(base: NSImage?, spec: StatusItemGlyphSpec, inset: CGFloat, in bounds: CGRect) {
        let context = NSGraphicsContext.current?.cgContext
        let transform = context?.userSpaceToDeviceSpaceTransform ?? .identity
        let scale = hypot(transform.a, transform.b)
        let designSize = StatusItemGlyphMetrics.defaultPointSize
        let proportion = min(bounds.width / designSize.width, bounds.height / designSize.height)
        let ink = spec.isTemplate ? NSColor.black : NSColor.labelColor
        let resolvedInset = min(max(0, inset * proportion), min(bounds.width, bounds.height) * 0.5)
        let baseArea = bounds.insetBy(dx: resolvedInset, dy: resolvedInset)
        switch base {
        case let base? where !baseArea.isEmpty && base.size.isPositiveFinite:
            let baseRect = AVMakeRect(aspectRatio: base.size, insideRect: baseArea).pixelAligned(scale: scale)
            base.draw(in: baseRect, from: .zero, operation: .sourceOver, fraction: 1)
        default: break
        }

        let area = StatusItemPixelGrid.snapRect(
            bounds.insetBy(dx: StatusItemGlyphMetrics.sparklineHorizontalInset * proportion, dy: StatusItemGlyphMetrics.sparklineVerticalInset * proportion), scale: scale)
        ink.setFill()
        StatusItemPixelGrid.sparklineColumnRects(values: spec.sparklineValues, in: area, scale: scale).forEach { column in
            NSBezierPath(roundedRect: column, xRadius: StatusItemGlyphMetrics.sparklineCornerRadius, yRadius: StatusItemGlyphMetrics.sparklineCornerRadius).fill()
        }

        switch spec.stackedLines {
        case let lines?:
            let rowHeight = bounds.height * 0.5
            let font = NSFont.monospacedDigitSystemFont(ofSize: StatusItemGlyphMetrics.stackedFontSize * proportion, weight: .semibold)
            [lines.bottom, lines.top].enumerated().forEach { index, value in
                let row = CGRect(x: bounds.minX, y: bounds.minY + CGFloat(index) * rowHeight, width: bounds.width, height: rowHeight)
                drawText(value, font: font, ink: ink, in: row, scale: scale, context: context)
            }
        case nil: break
        }

        switch spec.hasStatusDot ? StatusItemGlyphBadge.dot : nil {
        case let dot?: drawBadge(dot, atBottom: true, ink: ink, in: bounds, proportion: proportion, scale: scale, context: context)
        case nil: break
        }
        switch spec.badge {
        case let badge?: drawBadge(badge, atBottom: false, ink: ink, in: bounds, proportion: proportion, scale: scale, context: context)
        case nil: break
        }
    }

    private nonisolated static func drawBadge(_ badge: StatusItemGlyphBadge, atBottom: Bool, ink: NSColor, in bounds: CGRect, proportion: CGFloat, scale: CGFloat, context: CGContext?) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: StatusItemGlyphMetrics.badgeFontSize * proportion, weight: .bold)
        let halo = StatusItemGlyphMetrics.haloInset * proportion
        let labelInset = halo * 2
        let (requestedSize, text): (CGSize, String?) =
            switch badge {
            case .dot where atBottom: (CGSize(width: StatusItemGlyphMetrics.statusDotDiameter * proportion, height: StatusItemGlyphMetrics.statusDotDiameter * proportion), nil)
            case .dot: (CGSize(width: StatusItemGlyphMetrics.dotBadgeSize.width * proportion, height: StatusItemGlyphMetrics.dotBadgeSize.height * proportion), nil)
            case .pill(let label):
                (
                    CGSize(
                        width: max(StatusItemGlyphMetrics.pillBadgeSize.width * proportion, (label as NSString).size(withAttributes: [.font: font]).width + 2 * labelInset),
                        height: StatusItemGlyphMetrics.pillBadgeSize.height * proportion), label
                )
            }
        let outerWidth = min(bounds.width, requestedSize.width + 2 * halo)
        let outerHeight = min(bounds.height, requestedSize.height + 2 * halo)
        let haloRect = CGRect(x: bounds.maxX - outerWidth, y: atBottom ? bounds.minY : bounds.maxY - outerHeight, width: outerWidth, height: outerHeight).pixelAligned(scale: scale)
        let badgeRect = haloRect.insetBy(dx: halo, dy: halo).pixelAligned(scale: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .clear
        NSBezierPath(roundedRect: haloRect, xRadius: haloRect.height * 0.5, yRadius: haloRect.height * 0.5).fill()
        NSGraphicsContext.restoreGraphicsState()
        ink.setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: badgeRect.height * 0.5, yRadius: badgeRect.height * 0.5).fill()

        switch text {
        case let label?:
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            drawText(label, font: font, ink: .black, in: badgeRect.insetBy(dx: labelInset, dy: 0), scale: scale, context: context)
            NSGraphicsContext.restoreGraphicsState()
        case nil: break
        }
    }

    private nonisolated static func drawText(_ text: String, font: NSFont, ink: NSColor, in bounds: CGRect, scale: CGFloat, context: CGContext?) {
        switch context {
        case let context? where !text.isEmpty && !bounds.isEmpty:
            let attributes: [NSAttributedString.Key: Any] = [.font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): (ink.usingColorSpace(.deviceRGB) ?? .black).cgColor]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            let visible = CTLineGetTypographicBounds(line, nil, nil, nil) > bounds.width ? CTLineCreateTruncatedLine(line, bounds.width, .end, ellipsis) : line
            switch visible {
            case let line?:
                let pathBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                let inkBounds = pathBounds.isFiniteNonEmpty ? pathBounds : CTLineGetBoundsWithOptions(line, [])
                context.saveGState()
                context.clip(to: bounds)
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: bounds.midX - inkBounds.midX, y: bounds.midY - inkBounds.midY).pixelAligned(scale: scale)
                CTLineDraw(line, context)
                context.restoreGState()
            case nil: break
            }
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum StatusItemPixelGrid: Sendable {
    public static func snap(_ value: CGFloat, scale: CGFloat) -> CGFloat { value.pixelAligned(scale: scale) }

    public static func snapRect(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let factor = scale.isFinite && scale > 0 ? scale : 1
        let aligned = rect.pixelAligned(scale: factor)
        return CGRect(x: aligned.minX, y: aligned.minY, width: max(1 / factor, aligned.width), height: max(1 / factor, aligned.height))
    }

    public static func sparklineColumnRects(values: [Double], in bounds: CGRect, scale: CGFloat) -> [CGRect] {
        switch bounds.size {
        case let size where size.isPositiveFinite:
            let factor = scale.isFinite && scale > 0 ? scale : 1
            let minimumWidth = max(StatusItemGlyphMetrics.minimumColumnWidth, 2 / factor)
            let limit = Int(min(CGFloat(values.count), max(1, size.width / minimumWidth)))
            let capped = values.suffix(limit)
            let slotWidth = size.width / CGFloat(max(1, capped.count))
            let pixel = 1 / factor
            let barWidth = max(pixel, snap(slotWidth * StatusItemGlyphMetrics.sparklineFillRatio, scale: factor))
            return capped.enumerated().map { index, sample in
                let height = max(pixel, snap(size.height * CGFloat(normalizedSample(sample)), scale: factor))
                let x = snap(bounds.minX + CGFloat(index) * slotWidth + (slotWidth - barWidth) * 0.5, scale: factor)
                return CGRect(x: x, y: bounds.minY, width: barWidth, height: height)
            }
        default: return []
        }
    }

    fileprivate static func normalizedSample(_ sample: Double) -> Double { sample.isFinite ? min(max(sample, 0), 1) : 0 }
}
