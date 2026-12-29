internal import Algorithms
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
    private let drawn: LayerEdge

    public init(_ path: Path, drawnIn size: CGSize? = nil, growth: EffectLength = 0) {
        let outline = path.cgPath.normalized(using: .winding)
        let extent = Float(max(path.boundingRect.width, path.boundingRect.height))
        let tolerances = sequence(first: extent / 2048) { (held: Float) in held * 2 }
        let drawings = tolerances.prefix(8).lazy.map { tolerance in Self.edge(of: outline, within: tolerance) }
        let fitting = extent.isFinite && extent > 0 ? drawings.first { edge in edge.sides.count <= Int(effect_layer_most_sides) } : nil
        (self.path, self.size, self.growth, drawn) = (path, size, growth, fitting ?? LayerEdge(source: .regions))
    }

    public static func == (left: Self, right: Self) -> Bool { left.path == right.path && left.size == right.size && left.growth == right.growth }

    func edge(in frame: EffectFrame) -> LayerEdge {
        let layer = frame.bounds.size
        let scale = size.map { drawn in min(layer.width / drawn.width, layer.height / drawn.height) } ?? 1
        let shift =
            size.map { drawn -> SIMD2<Float> in
                let x = layer.width - scale * drawn.width
                let y = layer.height - scale * drawn.height
                return SIMD2(Float(x), Float(y)) / 2
            } ?? .zero
        var edge = scale.isFinite && scale > 0 ? drawn.placed(scaledBy: Float(scale), movedBy: shift) : LayerEdge(source: .regions)
        edge.regions = edge.regions.map { region in region.with { region in region.growth = Float(frame.points(growth)) } }
        return edge
    }

    private static func edge(of outline: CGPath, within tolerance: Float) -> LayerEdge {
        let contours = VectorSegment.contours(of: outline, closingOpenSubpaths: true).compactMap { contour -> (bounds: CGRect, sides: [effect_layer_side])? in
            let bends = contour.flatMap { segment in segment.quadratics(within: tolerance) }
            let corners = bends.flatMap { bend in arcs(bend.p0, bend.p1, bend.p2) }
            let held = bends.reduce((least: SIMD2<Float>(repeating: .infinity), most: SIMD2<Float>(repeating: -.infinity))) { held, bend in
                let (least, most): (SIMD2<Float>, SIMD2<Float>) = (simd_min(bend.p0, bend.p1), simd_max(bend.p0, bend.p1))
                return (simd_min(held.least, least), simd_max(held.most, most))
            }
            let bounds = CGRect(x: CGFloat(held.least.x), y: CGFloat(held.least.y), width: CGFloat(held.most.x - held.least.x), height: CGFloat(held.most.y - held.least.y))
            return corners.first.map { first in
                let closed = corners + [(corner: first.corner, bulge: 0)]
                return (bounds, closed.enumerated().map { index, side in effect_layer_side(corner: side.corner, bulge: side.bulge, opens: index == 0 ? 1 : 0) })
            }
        }
        let parts = contours.reduce([(bounds: CGRect, sides: [effect_layer_side])]()) { held, part in
            let (apart, met) = held.partitioned { other in other.bounds.intersects(part.bounds) }
            return apart + [met.reduce(part) { joined, other in (joined.bounds.union(other.bounds), joined.sides + other.sides) }]
        }
        return parts.map { part in LayerEdge(source: .regions, regions: [effect_layer_region(part.bounds).with { region in region.sides = UInt32(part.sides.count) }], sides: part.sides) }.joined(
            source: .regions)
    }

    private static func arcs(_ start: SIMD2<Float>, _ control: SIMD2<Float>, _ end: SIMD2<Float>, depth: Int = 6) -> [(corner: SIMD2<Float>, bulge: Float)] {
        let (leaving, arriving, chord) = (control - start, end - control, end - start)
        let (near, far, span) = (simd_length(leaving), simd_length(arriving), simd_length(chord))
        let turn = turned(leaving, arriving)
        switch abs(turn) {
        case _ where span <= 0: return []
        case _ where near <= 0 || far <= 0 || abs(turn) < 0x1p-10: return [(start, 0)]
        case 0.35... where depth > 0:
            let (first, second) = ((start + control) / 2, (control + end) / 2)
            let middle = (first + second) / 2
            return arcs(start, first, middle, depth: depth - 1) + arcs(middle, second, end, depth: depth - 1)
        default:
            let weighed: SIMD2<Float> = far * start + span * control + near * end
            let joint = weighed / (near + far + span)
            return [(start, turned(leaving, joint - start)), (joint, turned(chord, end - joint))]
        }
    }

    private static func turned(_ from: SIMD2<Float>, _ to: SIMD2<Float>) -> Float {
        let whole = simd_length(from) * simd_length(to) + simd_dot(from, to)
        return whole > 0 ? (from.x * to.y - from.y * to.x) / whole : .infinity
    }
}

// --- [DOCUMENTS]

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
