internal import Algorithms
internal import Containers
public import CoreGraphics
internal import Desktop
internal import EffectsLayout
internal import Encoding
internal import MemberwiseInit
internal import Rendering
public import SwiftUI
internal import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct PathOutline: Equatable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Sampling: Equatable, Sendable {
        public var usesEvenOddFill: Bool = false
        public var relativeTolerance: ClosedRange<Float> = 0x1p-11...0x1p-4

        public var fillRule: CGPathFillRule {
            get { usesEvenOddFill ? .evenOdd : .winding }
            set { usesEvenOddFill = newValue == .evenOdd }
        }
    }

    public let path: Path
    public let sampling: Sampling
    public let size: CGSize?
    public var growth: EffectLength
    private let origin: CGPoint
    private let unit: CGFloat
    private let drawn: LayerEdge

    var counts: (regions: Int, sides: Int, failures: [RenderingError.Refusal]) { (drawn.regions.count, drawn.sides.count, drawn.failures) }

    public init(_ path: Path, drawnIn size: CGSize? = nil, growth: EffectLength = 0, sampling: Sampling = .init()) {
        (self.path, self.size, self.growth, self.sampling) = (path, size, growth, sampling)
        let source = path.cgPath
        let bounds = source.boundingBox
        let extent = max(bounds.width, bounds.height)
        origin = bounds.isNull ? .zero : bounds.origin
        unit = extent.isFinite && extent > 0 ? extent : 1
        let tolerance = sampling.relativeTolerance
        let invalid: [RenderingError.Refusal?] = [
            size.flatMap { size in size.width > 0 && size.width.isFinite ? nil : .init(.invalid, at: "size.width", value: Double(size.width), stating: "The path canvas needs a finite positive width")
            },
            size.flatMap { size in
                size.height > 0 && size.height.isFinite ? nil : .init(.invalid, at: "size.height", value: Double(size.height), stating: "The path canvas needs a finite positive height")
            }, tolerance.lowerBound > 0 && tolerance.upperBound.isFinite ? nil : .init(.invalid, at: "sampling.relativeTolerance", stating: "Path tolerances must be finite and positive")
        ]
        let failures = invalid.compactMap(\.self)
        let transform = CGAffineTransform(a: 1 / unit, b: 0, c: 0, d: 1 / unit, tx: -origin.x / unit, ty: -origin.y / unit)
        switch failures.first {
        case .some: drawn = LayerEdge(source: .regions, failures: failures)
        case nil:
            let outline = VectorPath(source, transform: transform).cgPath()
            switch outline {
            case let outline? where bounds.size.isFinite: drawn = Self.fitted(outline.normalized(using: sampling.fillRule).componentsSeparated(), within: tolerance)
            default: drawn = LayerEdge(source: .regions, failures: [.init(.invalid, at: "path", stating: "A path needs finite coordinates and extents")])
            }
        }
    }

    public static func == (left: Self, right: Self) -> Bool { left.path == right.path && left.size == right.size && left.growth == right.growth && left.sampling == right.sampling }

    func edge(in frame: EffectFrame) -> LayerEdge {
        let layer = frame.bounds.size
        let growth = Float(frame.points(growth))
        switch drawn.failures.first {
        case .some: return drawn
        case nil where !growth.isFinite: return LayerEdge(source: .regions, failures: [.init(.invalid, at: "growth", value: Double(growth), stating: "Path growth must be finite")])
        case nil:
            let canvas = size.map { size in CGSize(width: size.width / unit, height: size.height / unit) }
            let scale = canvas.map { drawn in min(layer.width / drawn.width, layer.height / drawn.height) } ?? unit
            let x = origin.x / unit * scale + (canvas.map { drawn in (layer.width - scale * drawn.width) / 2 } ?? 0)
            let y = origin.y / unit * scale + (canvas.map { drawn in (layer.height - scale * drawn.height) / 2 } ?? 0)
            let shift = SIMD2(Float(x), Float(y))
            let fits = layer.isPositiveFinite && Float(scale) > 0 && Float(scale).isFinite && shift.isFinite && (shift + Float(scale)).isFinite
            return fits
                ? drawn.placed(scaledBy: Float(scale), movedBy: shift, growth: growth)
                : LayerEdge(source: .regions, failures: [.init(.invalid, at: "size", stating: "A path needs a representable placement of positive size")])
        }
    }

    private static func fitted(_ components: [CGPath], within tolerance: ClosedRange<Float>) -> LayerEdge {
        let excess = RenderingError.Refusal.count(components.count, within: 0...Int(effect_layer_most_regions), at: "path", of: "figures")
        switch excess {
        case let excess?: return LayerEdge(source: .regions, failures: [excess])
        case nil:
            let figures = components.map { figure in (bounds: figure.boundingBox, contours: VectorSegment.contours(of: figure, closingOpenSubpaths: true)) }
            let steps = sequence(first: tolerance.lowerBound) { step in step < tolerance.upperBound ? min(2 * step, tolerance.upperBound) : nil }
            let edge = steps.firstNonNil { step in Self.edge(of: figures, within: step) }
            let limit = Double(effect_layer_most_sides)
            return edge
                ?? LayerEdge(source: .regions, failures: [.init(.outside(0...limit), at: "path", stating: "The path needs more than \(effect_layer_most_sides) sides at the requested tolerance")])
        }
    }

    private static func edge(of figures: [(bounds: CGRect, contours: [[VectorSegment]])], within tolerance: Float) -> LayerEdge? {
        let step = max(tolerance / 2, .leastNonzeroMagnitude)
        let sides = figures.enumerated().lazy.flatMap { index, figure in
            figure.contours.lazy.flatMap { contour in
                let curves = contour.lazy.flatMap { segment in segment.quadratics(within: step) }
                let pieces = curves.lazy.flatMap { a, b, c in VectorSegment.monotonicQuadratics(from: a, control: b, to: c) }
                let corners = pieces.lazy.filter { $0.p0 != $0.p2 }.flatMap { a, b, c in Self.arcs(SIMD2(a), SIMD2(b), SIMD2(c), within: Double(step)) }
                let closing = contour.prefix(1).map { segment in (corner: segment.endpoints.start, bulge: Float.zero) }
                return chain(corners, closing).enumerated().lazy.map { offset, arc in (figure: index, side: effect_layer_side(corner: arc.corner, bulge: arc.bulge, opens: offset == 0 ? 1 : 0)) }
            }
        }
        let limit = Int(effect_layer_most_sides)
        let rows = Array(sides.prefix(limit + 1))
        switch rows.count {
        case ...limit:
            let regions = rows.chunked(on: \.figure).map { index, sides in
                effect_layer_region(figures[index].bounds).with { region in (region.first_side, region.sides) = (UInt32(sides.startIndex), UInt32(sides.count)) }
            }
            return LayerEdge(source: .regions, regions: regions, sides: rows.map(\.side))
        default: return nil
        }
    }

    private static func arcs(_ start: SIMD2<Double>, _ control: SIMD2<Double>, _ end: SIMD2<Double>, within tolerance: Double) -> some Sequence<(corner: SIMD2<Float>, bulge: Float)> {
        sequence(state: [(start, control, end)]) { pending -> (corner: SIMD2<Float>, bulge: Float)? in
            func first(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> (SIMD2<Float>, Float) {
                let (chord, arm) = (c - a, b - a)
                let square = simd.length_squared(chord)
                let length = square.squareRoot()
                let bulge = (arm.x * chord.y - arm.y * chord.x) / square
                let skew = abs(simd.dot(arm, chord) / square - 0.5)
                let bend = bulge * bulge
                let deviation = length * abs(bulge) * (skew + skew * skew + bend / 4) / (1 + bend)
                switch tolerance {
                case _ where length == 0 || length * abs(bulge) / 2 <= tolerance: return (SIMD2(a), 0)
                case deviation...: return (SIMD2(a), Float(bulge))
                default:
                    let (left, right) = ((a + b) / 2, (b + c) / 2)
                    let middle = (left + right) / 2
                    pending.append((middle, right, c))
                    return first(a, left, middle)
                }
            }
            return pending.popLast().map { a, b, c in first(a, b, c) }
        }
    }
}

extension PathOutline: Codable {
    private enum CodingKeys: CodingKey { case path, size, growth, sampling }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        let text: String = try stated.decode(forKey: .path)
        switch Path(text) {
        case let path?:
            self.init(path, drawnIn: try stated.decode(forKey: .size), growth: try stated.decode(forKey: .growth, default: 0), sampling: try stated.decode(forKey: .sampling, default: Sampling()))
        case nil: throw DecodingError.dataCorruptedError(forKey: .path, in: stated, debugDescription: "\(text) is no path. One states the points of a step before its letter: 0 0 m 10 0 l h")
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        try stated.encode(path.description, forKey: .path)
        try stated.encodeIfPresent(size, forKey: .size)
        try stated.encode(growth, forKey: .growth)
        try stated.encodeIfPresent(sampling == Sampling() ? nil : sampling, forKey: .sampling)
    }
}
