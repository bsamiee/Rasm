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

    public init(_ path: Path, drawnIn size: CGSize? = nil, growth: EffectLength = 0) {
        let extent = max(path.boundingRect.width, path.boundingRect.height)
        let unit = extent.isNormal ? extent.binade : 1
        var shrink = CGAffineTransform(scaleX: 1 / unit, y: 1 / unit)
        let outline = (unsafe path.cgPath.copy(using: &shrink) ?? path.cgPath).normalized(using: .winding)
        let figures = outline.componentsSeparated(using: .winding).map { figure in (bounds: figure.boundingBox, contours: VectorSegment.contours(of: figure, closingOpenSubpaths: true)) }
        let tolerances = sequence(first: Float(extent / unit) / 2048) { held in held * 2 }
        let isAdmitted = extent.isFinite && figures.count <= Int(effect_layer_most_regions)
        let fitting = tolerances.prefix(isAdmitted ? 8 : 0).lazy.compactMap { tolerance in Self.edge(of: figures, within: tolerance) }.first { _ in true }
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

    private static func edge(of figures: [(bounds: CGRect, contours: [[VectorSegment]])], within tolerance: Float) -> LayerEdge? {
        let most = Int(effect_layer_most_sides)
        return figures.reduce(LayerEdge?.some(LayerEdge(source: .regions))) { held, figure in
            held.flatMap { edge in
                let sides = figure.contours.flatMap { contour in Self.sides(of: contour, within: tolerance) }
                let region = effect_layer_region(figure.bounds).with { region in (region.first_side, region.sides) = (UInt32(edge.sides.count), UInt32(clamping: sides.count)) }
                let isFitting = edge.sides.count + sides.count <= most && sides.allSatisfy { side in side.corner.x.isFinite && side.corner.y.isFinite && side.bulge.isFinite }
                return isFitting ? LayerEdge(source: .regions, regions: edge.regions + (sides.isEmpty ? [] : [region]), sides: edge.sides + sides) : nil
            }
        }
    }

    private static func sides(of contour: [VectorSegment], within tolerance: Float) -> [effect_layer_side] {
        let bends = contour.flatMap { segment in segment.quadratics(within: tolerance) }
        let corners = bends.flatMap { bend in arcs(SIMD2<Double>(bend.p0), SIMD2<Double>(bend.p1), SIMD2<Double>(bend.p2)) }
        return (corners + corners.prefix(1).map { first in (first.corner, 0) }).enumerated().map { index, side in
            effect_layer_side(corner: SIMD2<Float>(side.corner), bulge: Float(side.bulge), opens: index == 0 ? 1 : 0)
        }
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
