public import CoreGraphics
public import CoreText

// --- [TYPES] ---------------------------------------------------------------------------

public struct GlyphOutline: Hashable, Sendable {
    let path: VectorPath
    let cubicTolerance: Float
    let cornerCosine: Float

    public init(contours: [[VectorSegment]], cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        path = VectorPath(contours: contours.map { contour in contour.filter(\.isFinite) }.filter { contour in !contour.isEmpty })
        self.cubicTolerance = cubicTolerance.isFinite && cubicTolerance > 0 ? cubicTolerance : 0.001
        self.cornerCosine = cornerCosine.isFinite ? min(max(cornerCosine, -1), 1) : 0.85
    }

    public init(font: CTFont, glyph: CGGlyph, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(path: CTFontCreatePathForGlyph(font, glyph, nil), cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }

    init(path: CGPath?, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(contours: path.map { VectorSegment.contours(of: $0.normalized(using: .winding)) } ?? [], cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }
}
