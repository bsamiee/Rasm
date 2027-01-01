public import CoreGraphics
public import CoreText

// --- [TYPES] ---------------------------------------------------------------------------

public struct GlyphOutline: Hashable, Sendable {
    public let path: VectorPath
    public let cubicTolerance: Float
    public let cornerCosine: Float

    public init(path: VectorPath, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.path = path
        self.cubicTolerance = cubicTolerance.isFinite && cubicTolerance > 0 ? cubicTolerance : 0.001
        self.cornerCosine = cornerCosine.isFinite ? min(max(cornerCosine, -1), 1) : 0.85
    }

    public init(contours: some Sequence<some Collection<VectorSegment>>, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(path: VectorPath(contours: contours.lazy.map { $0.lazy.filter(\.isFinite) }), cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }

    public init(font: CTFont, glyph: CGGlyph, transform: CGAffineTransform = .identity, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(path: font.path(for: glyph, transform: transform), cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }

    public init(path: CGPath?, using rule: CGPathFillRule = .winding, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(path: path.map { VectorPath($0.normalized(using: rule)) } ?? VectorPath(), cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }
}

extension CTFont { func path(for glyph: CGGlyph, transform: CGAffineTransform) -> CGPath? { withUnsafePointer(to: transform) { matrix in unsafe CTFontCreatePathForGlyph(self, glyph, matrix) } } }
