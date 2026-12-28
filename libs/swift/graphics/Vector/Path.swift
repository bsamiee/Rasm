internal import Algorithms
public import CoreGraphics
internal import MemberwiseInit
internal import Rendering
public import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private struct PathElement {
    let verb: vector_verb
    let points: [SIMD2<Float>]
}

public struct VectorPath: Hashable, Sendable {
    public private(set) var verbs: [vector_verb] = []
    public private(set) var points: [SIMD2<Float>] = []
    public private(set) var weights: [Float] = []
    public var seed: UInt32 = 0

    public init() {}

    public init(_ path: CGPath, transform: CGAffineTransform = .identity) { self.init(elements: path.elements(placedBy: transform)) }

    public init(_ segments: [VectorSegment]) {
        let contours = segments.chunked { previous, next in previous.endpoints.end == next.endpoints.start }
        let elements = contours.flatMap { contour -> [PathElement] in
            let start = contour[contour.startIndex].endpoints.start
            let drawn = contour.map { segment in PathElement(verb: segment.verb, points: Array(segment.points.dropFirst())) }
            let closing = contour.last?.endpoints.end == start ? [PathElement(verb: .close, points: [])] : []
            return [[PathElement(verb: .move, points: [start])], drawn, closing].flatMap(\.self)
        }
        self.init(elements: elements)
    }

    private init(elements: [PathElement]) { (verbs, points) = (elements.map(\.verb), elements.flatMap(\.points)) }

    // --- [ROWS]

    static func paths(_ rows: [vector_path], verbs: [vector_verb], points: [SIMD2<Float>], weights: [Float] = []) -> [Self] {
        var (verbs, points, weights) = (verbs[...], points[...], weights[...])
        return rows.map { row in
            var path = Self()
            path.verbs = Array(verbs.prefix(Int(row.verb_count)))
            path.points = Array(points.prefix(path.verbs.reduce(0) { count, verb in count + verb.pointCount }))
            path.weights = Array(weights.prefix(path.verbs.count { verb in verb == .conic }))
            path.seed = row.seed
            (verbs, points, weights) = (verbs.dropFirst(path.verbs.count), points.dropFirst(path.points.count), weights.dropFirst(path.weights.count))
            return path
        }
    }

    @unsafe static func lent(_ paths: [Self], by arena: RecordArena) -> vector_paths {
        let (verbs, points, weights) = (paths.flatMap(\.verbs), paths.flatMap(\.points), paths.flatMap(\.weights))
        return unsafe vector_paths(
            paths: arena.list(paths.map(\.record)), path_count: paths.count, verbs: arena.list(verbs), verb_count: verbs.count, points: arena.list(points), point_count: points.count,
            weights: arena.list(weights), weight_count: weights.count, samples: nil, sample_count: 0)
    }

    // --- [DRAWING]

    public mutating func move(to point: SIMD2<Float>) { append(.move, [point]) }

    public mutating func addLine(to end: SIMD2<Float>) { append(.line, [end]) }

    public mutating func addQuadCurve(to end: SIMD2<Float>, control: SIMD2<Float>) { append(.quadratic, [control, end]) }

    public mutating func addCurve(to end: SIMD2<Float>, control1: SIMD2<Float>, control2: SIMD2<Float>) { append(.cubic, [control1, control2, end]) }

    public mutating func addConic(to end: SIMD2<Float>, control: SIMD2<Float>, weight: Float) {
        append(.conic, [control, end])
        weights.append(weight)
    }

    public mutating func closeSubpath() { append(.close, []) }

    private mutating func append(_ verb: vector_verb, _ added: [SIMD2<Float>]) {
        verbs.append(verb)
        points += added
    }
}

extension vector_end {
    public static let round = Self(cap: .round)
    public static let butt = Self(cap: .butt)

    public init(cap: vector_cap, taper: Float = 0, reach: Float = 0, stray: Float = 0, arrow: SIMD2<Float> = .zero, arrowLean: Float = 0) {
        self.init(cap: cap, taper: taper, reach: reach, stray: stray, arrow: arrow, arrow_lean: arrowLean)
    }

    func scaled(by factor: Float) -> Self { Self(cap: cap, taper: taper * factor, reach: reach * factor, stray: stray, arrow: arrow * factor, arrowLean: arrow_lean) }
}

@MemberwiseInit(.public) public struct VectorStrokeStyle: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Width: Equatable, Sendable {
        public var position: Float
        public var left: Float
        public var right: Float
    }

    public static let standard = Self()

    public var start: vector_end = .round
    public var end: vector_end = .round
    public var nib: vector_nib = vector_nib()
    public var join: vector_join = .round
    public var miterLimit: Float = 1
    public var dashes: [Float] = []
    public var dashPhase: Float = 0
    public var dashFade: Float = 0
    public var fitsDashes: Bool = false
    public var offset: Float = 0
    public var bristleWidth: Float = 0
    public var bristleLength: Float = 0
    public var widths: [Width] = []
    public var space: vector_width_space = .path

    package var profile: [vector_width] {
        widths.sorted { one, other in one.position < other.position }.map { width in vector_width(position: width.position, left: width.left, right: width.right) }
    }

    package func record(width: Float, firstDash: Int, firstWidth: Int) -> vector_stroke {
        var record = vector_stroke()
        (record.width, record.offset, record.miter_limit, record.space) = (width, offset, miterLimit, space)
        (record.start, record.end, record.nib, record.join) = (start, end, nib, join)
        (record.bristle_width, record.bristle_length) = (bristleWidth, bristleLength)
        (record.dash_phase, record.dash_fade, record.dash_fit) = (dashPhase, dashFade, fitsDashes ? 1 : 0)
        (record.first_dash, record.dash_count) = (UInt32(firstDash), UInt32(dashes.count))
        (record.first_width, record.width_count) = (UInt32(firstWidth), UInt32(widths.count))
        return record
    }
}

@MemberwiseInit(.public) public struct VectorStroke: Equatable, Sendable {
    public var width: Float
    public var style: VectorStrokeStyle = .standard
}

// --- [SEGMENTS]

public enum VectorSegment: Hashable, Sendable {
    case line(SIMD2<Float>, SIMD2<Float>)
    case quadratic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
    case cubic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
}

extension VectorSegment {
    var points: [SIMD2<Float>] {
        switch self {
        case .line(let start, let end): [start, end]
        case .quadratic(let start, let control, let end): [start, control, end]
        case .cubic(let start, let first, let second, let end): [start, first, second, end]
        }
    }

    var endpoints: (start: SIMD2<Float>, end: SIMD2<Float>) {
        switch self {
        case .line(let start, let end), .quadratic(let start, _, let end), .cubic(let start, _, _, let end): (start, end)
        }
    }

    package var curve: vector_curve {
        switch self {
        case .line(let start, let end): .init(from: start, to: end)
        case .quadratic(let start, let control, let end): .init(from: start, control: control, to: end)
        case .cubic(let start, let first, let second, let end): .init(from: start, startControl: first, endControl: second, to: end)
        }
    }

    package var isFinite: Bool { points.allSatisfy(\.isFinite) }

    fileprivate var verb: vector_verb {
        switch self {
        case .line: .line
        case .quadratic: .quadratic
        case .cubic: .cubic
        }
    }

    // --- [CURVES]

    package func quadratics(within tolerance: Float, depth: Int = 12) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        switch self {
        case _ where !isFinite: []
        case .line(let start, let end): [(start, 0.5 * start + 0.5 * end, end)]
        case .quadratic(let start, let control, let end): [(start, control, end)]
        case .cubic(let start, let first, let second, let end): Self.quadratics(start, first, second, end, within: tolerance, depth: depth)
        }
    }

    private static func quadratics(
        _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>, within tolerance: Float, depth: Int
    ) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let thirdDifference = (d - a) - 3 * (c - b)
        switch simd_length_squared(thirdDifference) / 432 {
        case (tolerance * tolerance).nextUp... where depth > 0:
            let ab = 0.5 * a + 0.5 * b
            let bc = 0.5 * b + 0.5 * c
            let cd = 0.5 * c + 0.5 * d
            let first = 0.5 * ab + 0.5 * bc
            let second = 0.5 * bc + 0.5 * cd
            let middle = 0.5 * first + 0.5 * second
            return quadratics(a, ab, first, middle, within: tolerance, depth: depth - 1) + quadratics(middle, second, cd, d, within: tolerance, depth: depth - 1)
        default: return [(a, 0.5 * (b + c) + 0.25 * ((b - a) + (c - d)), d)]
        }
    }

    public static func monotonicQuadratics(
        from start: SIMD2<Float>, control: SIMD2<Float>, to end: SIMD2<Float>
    ) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let incoming = control - start
        let bend = incoming - (end - control)
        let turns = [(incoming.x, bend.x), (incoming.y, bend.y)].compactMap { speed, change -> Float? in
            let (turn, margin): (Float, Float) = (speed / change, 1e-4)
            let isWithin = turn > margin && turn < 1 - margin
            return abs(change) > 1e-6 && isWithin ? turn : nil
        }
        let inner = Array(turns.sorted().uniqued())
        let stops: [Float] = [[0], inner, [1]].flatMap(\.self)
        func mixed(_ first: SIMD2<Float>, _ last: SIMD2<Float>, _ share: Float) -> SIMD2<Float> {
            let rest: Float = 1 - share
            return rest * first + share * last
        }
        func blossom(_ u: Float, _ v: Float) -> SIMD2<Float> { mixed(mixed(start, control, u), mixed(control, end, u), v) }
        return [start, control, end].allSatisfy(\.isFinite) ? stops.adjacentPairs().map { first, last in (blossom(first, first), blossom(first, last), blossom(last, last)) } : []
    }

    // --- [CONTOURS]

    public static func contours(of path: CGPath, transform: CGAffineTransform = .identity, closingOpenSubpaths: Bool = false) -> [[Self]] {
        struct Pen {
            var contours: [[VectorSegment]] = []
            var drawn: [VectorSegment] = []
            var start = SIMD2<Float>.zero
            var place = SIMD2<Float>.zero

            mutating func draw(_ segment: VectorSegment) {
                drawn.append(segment)
                place = segment.endpoints.end
            }

            mutating func lift(closing: Bool) {
                let seam: [VectorSegment] = closing && place != start ? [.line(place, start)] : []
                let contour: [VectorSegment] = drawn + seam
                contours += drawn.isEmpty ? [] : [contour]
                (drawn, place) = ([], start)
            }
        }

        var pen = path.elements(placedBy: transform).reduce(into: Pen()) { pen, element in
            let points = element.points
            switch element.verb {
            case .move:
                pen.lift(closing: closingOpenSubpaths)
                (pen.start, pen.place) = (points[0], points[0])
            case .line: pen.draw(.line(pen.place, points[0]))
            case .quadratic, .conic: pen.draw(.quadratic(pen.place, points[0], points[1]))
            case .cubic: pen.draw(.cubic(pen.place, points[0], points[1], points[2]))
            case .close: pen.lift(closing: true)
            }
        }
        pen.lift(closing: closingOpenSubpaths)
        return pen.contours
    }

    package static func places(along path: CGPath, every spacing: Float) -> [SIMD2<Float>] {
        contours(of: path.flattened(threshold: 0.25)).flatMap { contour -> [SIMD2<Float>] in
            let ends = contour.map(\.endpoints)
            let lengths = ends.map { ends in simd_distance(ends.start, ends.end) }.reductions(0, +)
            let whole = lengths.last ?? 0
            let stated: Float = spacing > 0 ? (whole / spacing).rounded() : 1
            let steps = Int(min(max(1, stated), 0x1p16))
            let last: Int = ends.first?.start == ends.last?.end ? steps - 1 : steps
            return (0...last).map { step in
                let along: Float = whole * Float(step) / Float(steps)
                let beyond = lengths.partitioningIndex { length in length > along }
                let piece = min(max(0, beyond - 1), ends.count - 1)
                let length = lengths[piece + 1] - lengths[piece]
                let share: Float = length > 0 ? (along - lengths[piece]) / length : 0
                return simd_mix(ends[piece].start, ends[piece].end, SIMD2(repeating: share))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGPath {
    fileprivate func elements(placedBy transform: CGAffineTransform) -> [PathElement] {
        var elements: [PathElement] = []
        unsafe applyWithBlock { pointer in
            let element = unsafe pointer.pointee
            let stated: (verb: vector_verb, count: Int)? =
                switch unsafe element.type {
                case .moveToPoint: (.move, 1)
                case .addLineToPoint: (.line, 1)
                case .addQuadCurveToPoint: (.quadratic, 2)
                case .addCurveToPoint: (.cubic, 3)
                case .closeSubpath: (.close, 0)
                @unknown default: nil
                }
            elements += [stated].compactMap(\.self).map { verb, count in
                let points = (0..<count).map { index in
                    let point = unsafe element.points[index].applying(transform)
                    return SIMD2(Float(point.x), Float(point.y))
                }
                return PathElement(verb: verb, points: points)
            }
        }
        return elements
    }
}

extension vector_verb {
    fileprivate var pointCount: Int {
        switch self {
        case .move, .line: 1
        case .quadratic, .conic: 2
        case .cubic: 3
        case .close: 0
        }
    }
}

extension vector_cap {
    public init(_ cap: CGLineCap) {
        self =
            switch cap {
            case .square: .square
            case .round: .round
            default: .butt
            }
    }
}

extension vector_join {
    public init(_ join: CGLineJoin) {
        self =
            switch join {
            case .round: .round
            case .bevel: .bevel
            default: .miter
            }
    }
}
