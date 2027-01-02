internal import Algorithms
public import AppKit
public import CoreGraphics
public import CoreText
public import Desktop
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension Capture {
    @MemberwiseInit(.public) public struct AnnotationStyle: Decodable, Sendable {
        private enum CodingKeys: CodingKey {
            case fillColor
            case textColor
            case fontSize
            case lineWidth
            case horizontalPadding
        }

        private enum Component: CodingKey {
            case red
            case green
            case blue
            case alpha
        }

        public static let standard = Self()

        public var fillColor: CGColor = NSColor.systemRed.cgColor
        public var textColor: CGColor = NSColor.white.cgColor
        public var font: CTFontUIFontType = .smallSystem
        public var fontSize: CGFloat = NSFont.smallSystemFontSize
        public var lineWidth: CGFloat = 1
        public var horizontalPadding: CGFloat? = nil
        public var sides: [Direction] = [.up, .down, .right, .left]

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            func color(_ key: CodingKeys, default fallback: CGColor) throws(any Error) -> CGColor {
                let components = try fields.contains(key) ? fields.nestedContainer(keyedBy: Component.self, forKey: key) : nil
                return try components.map { channels in
                    func value(_ channel: Component) throws(any Error) -> CGFloat { try channels.superDecoder(forKey: channel).decode(within: 0...1) }
                    return try CGColor(srgbRed: value(.red), green: value(.green), blue: value(.blue), alpha: channels.contains(.alpha) ? value(.alpha) : 1)
                } ?? fallback
            }
            fillColor = try color(.fillColor, default: fillColor)
            textColor = try color(.textColor, default: textColor)
            func length(_ key: CodingKeys, minimum: CGFloat = .leastNonzeroMagnitude) throws(any Error) -> CGFloat? {
                try fields.contains(key) ? fields.superDecoder(forKey: key).decode(within: minimum...CGFloat.greatestFiniteMagnitude) : nil
            }
            fontSize = try length(.fontSize) ?? fontSize
            lineWidth = try length(.lineWidth) ?? lineWidth
            horizontalPadding = try length(.horizontalPadding, minimum: 0)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Direction {
    fileprivate func origin(of size: CGSize, beside frame: CGRect) -> CGPoint {
        switch self {
        case .up: CGPoint(x: frame.minX, y: frame.minY - size.height)
        case .down: CGPoint(x: frame.minX, y: frame.maxY)
        case .right: CGPoint(x: frame.maxX, y: frame.minY)
        case .left: CGPoint(x: frame.minX - size.width, y: frame.minY)
        }
    }
}

extension CGImage {
    func captureCrop(_ region: CGRect, in frame: CGRect) -> (image: CGImage, frame: CGRect)? {
        region.capturePixels(in: frame, size: CGSize(width: width, height: height), aligning: .alignAllEdgesOutward).flatMap { crop in cropping(to: crop.pixels).map { image in (image, crop.frame) } }
    }

    func annotated(with annotations: [Capture.Annotation], in area: CGRect, windows: [CGWindowID] = [], style: Capture.AnnotationStyle = .standard) throws(AutomationError) -> CGImage {
        let shown = annotations.isEmpty ? [] : Set(windows)
        let meeting = area.isFiniteNonEmpty ? annotations.filter { $0.window.map(shown.contains) != false && $0.frame.intersection(area).isFiniteNonEmpty } : []
        return try meeting.isEmpty ? self : marked(with: meeting, in: area, style: style)
    }

    private func marked(with annotations: [Capture.Annotation], in area: CGRect, style: Capture.AnnotationStyle) throws(AutomationError) -> CGImage {
        let scale = (x: CGFloat(width) / area.width, y: CGFloat(height) / area.height)
        let point = max(1, 1 / min(scale.x, scale.y))
        let font = CTFont(style.font, size: style.fontSize * point)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ]
        let frames = annotations.map(\.frame)
        let labels = annotations.reduce(into: [(box: CGRect, line: CTLine, position: CGPoint)]()) { placed, annotation in
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: annotation.label, attributes: attributes))
            let bounds = CTLineGetBoundsWithOptions(line, .excludeTypographicLeading)
            let padding = style.horizontalPadding.map { $0 * point } ?? bounds.maxY / 4
            let size = CGSize(width: bounds.width + 2 * padding, height: bounds.height)
            let frame = annotation.frame
            let corner = CGPoint(x: min(max(frame.minX, area.minX), area.maxX - size.width), y: min(max(frame.minY, area.minY), area.maxY - size.height))
            func isFree(_ spot: CGRect) -> Bool { area.contains(spot) && !placed.contains { spot.intersection($0.box).isFiniteNonEmpty } }
            let adjoining = style.sides.lazy.map { side in CGRect(origin: side.origin(of: size, beside: frame), size: size) }.first { spot in
                isFree(spot) && !frames.contains { other in !other.contains(frame) && spot.intersection(other).isFiniteNonEmpty }
            }
            let clamped = CGRect(origin: corner, size: size)
            func fallback() -> CGRect {
                let edges = product(chain([area.minY], placed.lazy.map(\.box.maxY)).sorted(), chain([area.minX], placed.lazy.map(\.box.maxX)).sorted())
                return edges.lazy.map { y, x in CGRect(origin: CGPoint(x: x, y: y), size: size) }.first(where: isFree) ?? clamped
            }
            let box = adjoining ?? (isFree(clamped) ? clamped : fallback())
            placed.append((box: box, line: line, position: CGPoint(x: box.minX + padding, y: box.minY + bounds.maxY)))
        }
        let context = try AutomationError.require(CGContext(width: width, height: height), or: .absent)
        context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.concatenate(CGAffineTransform(translationX: 0, y: CGFloat(height)).scaledBy(x: scale.x, y: -scale.y).translatedBy(x: -area.minX, y: -area.minY))
        context.setLineWidth(style.lineWidth * point)
        context.setStrokeColor(style.fillColor)
        context.addRects(frames)
        context.strokePath()
        context.setFillColor(style.fillColor)
        context.fill(labels.map(\.box))
        context.setFillColor(style.textColor)
        labels.forEach { label in
            context.saveGState()
            context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            context.textPosition = label.position
            CTLineDraw(label.line, context)
            context.restoreGState()
        }
        return try AutomationError.require(context.makeImage(), or: .absent)
    }
}
