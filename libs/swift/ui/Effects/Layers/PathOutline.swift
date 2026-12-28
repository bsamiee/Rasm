internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
public import SwiftUI
internal import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct PathOutline: Equatable, Sendable {
    private struct Part: Sendable {
        let bounds: CGRect
        let sides: [effect_layer_side]
    }

    public let path: Path
    public let size: CGSize?
    public var growth: EffectLength
    private let parts: [Part]

    public init(_ path: Path, drawnIn size: CGSize? = nil, growth: EffectLength = 0) {
        let outline = path.cgPath.normalized(using: .winding)
        let extent = Float(max(path.boundingRect.width, path.boundingRect.height))
        let drawings = sequence(first: extent / 2048) { held in 2 * held }.prefix(8).lazy.map { tolerance in Self.parts(of: outline, within: tolerance) }
        (self.path, self.size, self.growth) = (path, size, growth)
        parts = extent.isFinite && extent > 0 ? drawings.first { parts in parts.reduce(0) { count, part in count + part.sides.count } <= Int(effect_layer_most_sides) } ?? [] : []
    }

    public static func == (left: Self, right: Self) -> Bool { left.path == right.path && left.size == right.size && left.growth == right.growth }
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PathOutline {
    internal func edges(in frame: EffectFrame) -> [LayerEdge] {
        let layer = frame.bounds.size
        let scale = size.map { drawn in min(layer.width / drawn.width, layer.height / drawn.height) } ?? 1
        let shift = size.map { drawn in CGPoint(x: (layer.width - scale * drawn.width) / 2, y: (layer.height - scale * drawn.height) / 2) } ?? .zero
        let placed = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: shift.x, ty: shift.y)
        let place = SIMD2(Float(shift.x), Float(shift.y))
        return !scale.isFinite || scale <= 0
            ? []
            : parts.map { part in
                var region = SurfaceRegion(part.bounds.applying(placed)).record(isRTL: false)
                (region.growth, region.sides) = (Float(frame.points(growth)), UInt32(part.sides.count))
                let sides = part.sides.map { side in effect_layer_side(corner: side.corner * Float(scale) + place, bulge: side.bulge, opens: side.opens) }
                return LayerEdge(source: .regions, regions: [region], sides: sides)
            }
    }

    private static func parts(of outline: CGPath, within tolerance: Float) -> [Part] {
        VectorSegment.contours(of: outline, closingOpenSubpaths: true).compactMap { contour -> Part? in
            let bends = contour.flatMap { segment in segment.quadratics(within: tolerance) }
            let corners = bends.flatMap { bend in arcs(bend.p0, bend.p1, bend.p2) }
            let held = bends.reduce((least: SIMD2<Float>(repeating: .infinity), most: SIMD2<Float>(repeating: -.infinity))) { held, bend in
                (simd_min(held.least, simd_min(bend.p0, bend.p1)), simd_max(held.most, simd_max(bend.p0, bend.p1)))
            }
            let bounds = CGRect(x: CGFloat(held.least.x), y: CGFloat(held.least.y), width: CGFloat(held.most.x - held.least.x), height: CGFloat(held.most.y - held.least.y))
            return corners.first.map { first in
                let closed = corners + [(corner: first.corner, bulge: 0)]
                return Part(bounds: bounds, sides: closed.enumerated().map { index, side in effect_layer_side(corner: side.corner, bulge: side.bulge, opens: index == 0 ? 1 : 0) })
            }
        }.reduce([]) { held, part in
            let (apart, met) = held.partitioned { other in other.bounds.intersects(part.bounds) }
            return apart + [met.reduce(part) { joined, other in Part(bounds: joined.bounds.union(other.bounds), sides: joined.sides + other.sides) }]
        }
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
            let inner = far * start + span * control + near * end
            let joint = inner / (near + far + span)
            return [(start, turned(leaving, joint - start)), (joint, turned(chord, end - joint))]
        }
    }

    private static func turned(_ from: SIMD2<Float>, _ to: SIMD2<Float>) -> Float {
        let whole = simd_length(from) * simd_length(to) + simd_dot(from, to)
        return whole > 0 ? (from.x * to.y - from.y * to.x) / whole : .infinity
    }
}
