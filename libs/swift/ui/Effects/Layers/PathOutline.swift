internal import Containers
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Rendering
public import SwiftUI
internal import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct PathOutline: Equatable, Sendable {
    public let path: Path
    public let size: CGSize?
    public var growth: EffectLength
    private let unit: CGFloat
    private let drawn: LayerEdge

    var counts: (regions: Int, sides: Int) { (drawn.regions.count, drawn.sides.count) }

    public init(_ path: Path, drawnIn size: CGSize? = nil, growth: EffectLength = 0) {
        let bounds = path.cgPath.boundingBox
        let extent = max(bounds.width, bounds.height)
        let unit = extent.isNormal ? extent.binade : 1
        let outline = path.applying(CGAffineTransform(scaleX: 1 / unit, y: 1 / unit))
        let components = extent.isFinite ? outline.cgPath.normalized(using: .winding).componentsSeparated(using: .winding) : []
        let isAdmitted = extent.isFinite && components.count <= Int(effect_layer_most_regions)
        let figures = (isAdmitted ? components : []).map { figure in (bounds: figure.boundingBox, contours: VectorSegment.contours(of: figure, closingOpenSubpaths: true)) }
        let tolerances = sequence(first: Float(extent / unit) / 2048) { held in held * 2 }
        let fitting = tolerances.prefix(isAdmitted ? 8 : 0).lazy.compactMap { tolerance in try? Self.edge(of: figures, within: tolerance) }.first { _ in true }
        let excess = RenderingError.refused(
            .init(.invalid, at: "path", stating: "An outline takes \(effect_layer_most_regions) finite figures and \(effect_layer_most_sides) sides, and this path asks for more"))
        (self.path, self.size, self.growth, self.unit, drawn) = (path, size, growth, unit, fitting ?? LayerEdge(source: .regions, refusal: excess))
    }

    public static func == (left: Self, right: Self) -> Bool { left.path == right.path && left.size == right.size && left.growth == right.growth }

    func edge(in frame: EffectFrame) -> LayerEdge {
        let layer = frame.bounds.size
        let scale = size.map { drawn in min(layer.width / drawn.width, layer.height / drawn.height) } ?? 1
        let shift = size.map { drawn in CGSize(width: layer.width - scale * drawn.width, height: layer.height - scale * drawn.height).extent / 2 } ?? .zero
        let unplaced = LayerEdge(source: .regions, refusal: .refused(.init(.invalid, at: "size", stating: "A path is drawn in a size above 0")))
        var edge = scale.isFinite && scale > 0 ? drawn.placed(scaledBy: Float(scale * unit), movedBy: shift) : unplaced
        edge.regions = edge.regions.map { region in region.with { region in region.growth = Float(frame.points(growth)) } }
        return edge
    }

    private static func edge(of figures: [(bounds: CGRect, contours: [[VectorSegment]])], within tolerance: Float) throws(RenderingError) -> LayerEdge {
        let most = Int(effect_layer_most_sides)
        var edge = LayerEdge(source: .regions)
        edge.regions.reserveCapacity(figures.count)
        try figures.forEach { figure throws(RenderingError) in
            let first = edge.sides.count
            try figure.contours.forEach { contour throws(RenderingError) in
                let start = edge.sides.count
                let bends = contour.lazy.flatMap { segment in segment.quadratics(within: tolerance) }
                let corners = bends.lazy.flatMap { bend in arcs(SIMD2<Double>(bend.p0), SIMD2<Double>(bend.p1), SIMD2<Double>(bend.p2)) }
                try corners.forEach { corner, bulge throws(RenderingError) in
                    let side = effect_layer_side(corner: SIMD2<Float>(corner), bulge: Float(bulge), opens: edge.sides.count == start ? 1 : 0)
                    try RenderingError.require(edge.sides.count + 1 < most && side.corner.isFinite && side.bulge.isFinite, .parameters)
                    edge.sides.append(side)
                }
                let closing = edge.sides[start...].prefix(1).map { side in effect_layer_side(corner: side.corner, bulge: 0, opens: 0) }
                edge.sides.append(contentsOf: closing)
            }
            let count = edge.sides.count - first
            let region = effect_layer_region(figure.bounds).with { region in (region.first_side, region.sides) = (UInt32(first), UInt32(count)) }
            edge.regions.append(contentsOf: count > 0 ? [region] : [])
        }
        return edge
    }

    private static func arcs(_ start: SIMD2<Double>, _ control: SIMD2<Double>, _ end: SIMD2<Double>, depth: Int = 6) -> [(corner: SIMD2<Double>, bulge: Double)] {
        let (leaving, arriving) = (control - start, end - control)
        let (near, far, span) = (simd_length(leaving), simd_length(arriving), simd_length(end - start))
        func cut(at share: Double) -> (first: SIMD2<Double>, middle: SIMD2<Double>, second: SIMD2<Double>) {
            let (first, second) = (simd_mix(start, control, SIMD2(repeating: share)), simd_mix(control, end, SIMD2(repeating: share)))
            return (first, simd_mix(first, second, SIMD2(repeating: share)), second)
        }
        switch turned(leaving, arriving) {
        case _ where near <= 0 || far <= 0: return span > 0 ? [(start, 0)] : []
        case nil:
            let peak = cut(at: near / (near + far)).middle
            return [(start, peak), (peak, end)].filter { from, to in from != to }.map { from, _ in (from, 0) }
        case let turn? where abs(turn) < 0x1p-10: return [(start, 0)]
        case let turn? where abs(turn) >= 0.35 && depth > 0:
            let (first, middle, second) = cut(at: 0.5)
            return arcs(start, first, middle, depth: depth - 1) + arcs(middle, second, end, depth: depth - 1)
        case .some:
            let joint = (far * start + span * control + near * end) / (near + far + span)
            return [(start, turned(leaving, joint - start) ?? 0), (joint, turned(end - start, end - joint) ?? 0)]
        }
    }

    private static func turned(_ from: SIMD2<Double>, _ to: SIMD2<Double>) -> Double? {
        let (whole, along, across) = (simd_length(from) * simd_length(to), simd_dot(from, to), from.x * to.y - from.y * to.x)
        return along >= 0 ? whole > 0 ? across / (whole + along) : 0 : across == 0 ? nil : (whole - along) / across
    }
}

extension PathOutline: Codable {
    private enum CodingKeys: CodingKey { case path, size, growth }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        let text: String = try stated.decode(forKey: .path)
        switch Path(text) {
        case let path?: self.init(path, drawnIn: try stated.decode(forKey: .size), growth: try stated.decode(forKey: .growth, default: 0))
        case nil: throw DecodingError.dataCorruptedError(forKey: .path, in: stated, debugDescription: "\(text) is no path. One states the points of a step before its letter: 0 0 m 10 0 l h")
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        try stated.encode(path.description, forKey: .path)
        try stated.encodeIfPresent(size, forKey: .size)
        try stated.encode(growth, forKey: .growth)
    }
}
