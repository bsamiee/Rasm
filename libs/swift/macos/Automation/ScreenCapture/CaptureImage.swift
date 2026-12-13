@unsafe @preconcurrency public import CoreGraphics
internal import CoreText
internal import Desktop
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

extension Capture {
    public struct AnnotationStyle: Sendable {
        public static let standard = Self()

        public var fillColor: CGColor
        public var textColor: CGColor
        public var fontSize: CGFloat
        public var fallbackFontName: String

        public init(
            fillColor: CGColor = CGColor(srgbRed: 1, green: 0.231, blue: 0.188, alpha: 1), textColor: CGColor = CGColor(gray: 1, alpha: 1), fontSize: CGFloat = 11,
            fallbackFontName: String = "SFMono-Semibold"
        ) {
            (self.fillColor, self.textColor, self.fontSize, self.fallbackFontName) = (fillColor, textColor, fontSize, fallbackFontName)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGImage {
    func annotated(with annotations: [Capture.Annotation], in area: CGRect, style: Capture.AnnotationStyle = .standard) throws(AutomationError) -> CGImage {
        let meeting = area.isFiniteNonEmpty ? annotations.filter { annotation in annotation.frame.intersects(area) } : []
        return try meeting.isEmpty ? self : marked(with: meeting, in: area, style: style)
    }

    private func marked(with annotations: [Capture.Annotation], in area: CGRect, style: Capture.AnnotationStyle) throws(AutomationError) -> CGImage {
        let absent = AutomationError(.absent)
        let scale = (x: CGFloat(width) / area.width, y: CGFloat(height) / area.height)
        let point = max(1, 1 / min(scale.x, scale.y))
        let font = CTFontCreateUIFontForLanguage(.smallSystem, style.fontSize * point, nil) ?? CTFontCreateWithName(style.fallbackFontName as CFString, style.fontSize * point, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ]
        let frames = annotations.map(\.frame)
        let labels = annotations.reduce(into: [(box: CGRect, line: CTLine, baseline: CGFloat)]()) { placed, annotation in
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: annotation.label, attributes: attributes))
            let bounds = CTLineGetBoundsWithOptions(line, .excludeTypographicLeading)
            let size = CGSize(width: bounds.width + bounds.maxY / 2, height: bounds.height)
            let frame = annotation.frame
            let corner = CGPoint(x: min(max(frame.minX, area.minX), area.maxX - size.width), y: min(max(frame.minY, area.minY), area.maxY - size.height))
            let box =
                [CGPoint(x: frame.minX, y: frame.minY - size.height), CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.minY), CGPoint(x: frame.minX - size.width, y: frame.minY)]
                .map { origin in CGRect(origin: origin, size: size) }.first { spot in
                    area.contains(spot) && placed.allSatisfy { held in !spot.intersects(held.box) } && frames.allSatisfy { other in other.contains(frame) || !spot.intersects(other) }
                } ?? CGRect(origin: corner, size: size)
            placed.append((box: box, line: line, baseline: bounds.maxY))
        }
        let space = (colorSpace?.model == .rgb ? colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)
        let context: CGContext =
            switch space.flatMap({ space in
                unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast))
            }) {
            case let context?: context
            case nil: throw absent
            }
        context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.concatenate(CGAffineTransform(translationX: 0, y: CGFloat(height)).scaledBy(x: scale.x, y: -scale.y).translatedBy(x: -area.minX, y: -area.minY))
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.setLineWidth(point)
        context.setStrokeColor(style.fillColor)
        context.addRects(frames)
        context.strokePath()
        context.setFillColor(style.fillColor)
        context.fill(labels.map(\.box))
        context.setFillColor(style.textColor)
        labels.forEach { label in
            context.textPosition = CGPoint(x: label.box.minX + label.baseline / 4, y: label.box.minY + label.baseline)
            CTLineDraw(label.line, context)
        }
        return switch context.makeImage() {
        case let marked?: marked
        case nil: throw absent
        }
    }
}
