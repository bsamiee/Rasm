internal import Algorithms
public import CoreGraphics
public import CoreText
internal import ShadingLayout
internal import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct GlyphOutline: Hashable, Sendable {
    let contours: [[VectorSegment]]
    let cubicTolerance: Float
    private let cornerCosine: Float

    public init(contours: [[VectorSegment]], cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.contours = contours.map { contour in contour.filter(\.isFinite) }.filter { contour in !contour.isEmpty }
        self.cubicTolerance = cubicTolerance.isFinite && cubicTolerance > 0 ? cubicTolerance : 0.001
        self.cornerCosine = cornerCosine.isFinite ? min(max(cornerCosine, -1), 1) : 0.85
    }

    private func closed(_ contour: [VectorSegment]) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>, source: Int)] {
        let pieces = contour.enumerated().flatMap { source, segment in segment.quadratics(within: cubicTolerance).map { (p0: $0.p0, p1: $0.p1, p2: $0.p2, source: source) } }
        let edges = pieces.filter { edge in edge.p0 != edge.p2 || edge.p0 != edge.p1 }
        switch (edges.first, edges.last) {
        case (let first?, let last?) where last.p2 != first.p0:
            let middle = last.p2 * 0.5 + first.p0 * 0.5
            return edges + [(p0: last.p2, p1: middle, p2: first.p0, source: contour.count)]
        default: return edges
        }
    }

    public init(font: CTFont, glyph: CGGlyph, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(path: CTFontCreatePathForGlyph(font, glyph, nil), cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }

    init(path: CGPath?, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(contours: path.map { VectorSegment.contours(of: $0.normalized(using: .winding)) } ?? [], cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }

    private static func tangent(_ start: SIMD2<Float>, _ control: SIMD2<Float>, _ end: SIMD2<Float>) -> SIMD2<Float> { (start == control ? end : control) - start }

    func arcs() -> [vector_arc] {
        contours.flatMap { contour in
            let edges = closed(contour)
            let corners = chain(edges, edges.prefix(1)).adjacentPairs().map { prior, next in
                let incoming = -Self.tangent(prior.p2, prior.p1, prior.p0)
                let outgoing = Self.tangent(next.p0, next.p1, next.p2)
                return prior.source != next.source && simd_dot(incoming, outgoing) < cornerCosine * simd_length(incoming) * simd_length(outgoing)
            }
            let (red, green, blue): (UInt32, UInt32, UInt32) = (1, 1 << 1, 1 << 2)
            let pairs = [red | green, green | blue, blue | red]
            let count = corners.count(where: { $0 })
            let seam =
                switch count {
                case 0, 1: red | green | blue
                case _ where (count - 1).isMultiple(of: pairs.count): pairs[1]
                default: pairs[(count - 1) % pairs.count]
                }
            let channels = [seam] + pairs.cycled().prefix(max(0, count - 1)) + [seam]
            let runs = edges.indices.lazy.chunked { index, _ in !corners[index] }
            return zip(runs, channels).flatMap { run, channel in
                run.flatMap { index in
                    let edge = edges[index]
                    return VectorSegment.monotonicQuadratics(from: edge.p0, control: edge.p1, to: edge.p2).map { part in vector_arc(start: part.p0, control: part.p1, end: part.p2, placed: channel) }
                }
            }
        }
    }
}
