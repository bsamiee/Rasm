internal import Algorithms
internal import Containers
public import CoreGraphics
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPath: Hashable, Sendable {
    public private(set) var verbs: [vector_verb] = []
    public private(set) var points: [SIMD2<Float>] = []
    public private(set) var weights: [Float] = []
    public var seed: UInt32 = 0

    public init() {}

    public init(_ path: CGPath, transform: CGAffineTransform = .identity) { path.traverse(placedBy: transform) { verb, points in append(verb, points) } }

    public init(_ segments: [VectorSegment]) { self.init(contours: segments.chunked { previous, next in previous.endpoints.end == next.endpoints.start }) }

    init(contours: some Sequence<some BidirectionalCollection<VectorSegment>>) {
        let drawn = contours.filter { contour in !contour.isEmpty }
        verbs = drawn.flatMap { contour -> [vector_verb] in
            let closing: [vector_verb] = contour.last?.endpoints.end == contour.first?.endpoints.start ? [.close] : []
            return [.move] + contour.map(\.verb) + closing
        }
        points = drawn.flatMap { contour in contour.prefix(1).map(\.endpoints.start) + contour.flatMap { segment in segment.points.dropFirst() } }
    }

    // --- [ROWS]

    static func paths(
        _ rows: some Collection<vector_path>, verbs: some RandomAccessCollection<vector_verb>, points: some RandomAccessCollection<SIMD2<Float>>, weights: some RandomAccessCollection<Float>
    ) -> [Self] {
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
        let rows = paths.map { path in vector_path(verb_count: UInt32(clamping: path.verbs.count), sample_count: 0, seed: path.seed) }
        let (verbs, points, weights) = (paths.flatMap(\.verbs), paths.flatMap(\.points), paths.flatMap(\.weights))
        return unsafe vector_paths(
            paths: arena.buffer(rows), path_count: rows.count, verbs: arena.buffer(verbs), verb_count: verbs.count, points: arena.buffer(points), point_count: points.count,
            weights: arena.buffer(weights), weight_count: weights.count, samples: nil, sample_count: 0)
    }

    public func placements(every spacing: Float) -> [vector_mark] { placements(vector_pattern().with { pattern in pattern.spacing = spacing }) }

    public func placements(_ pattern: vector_pattern, stations: [vector_pattern_station] = []) -> [vector_mark] {
        RecordArena.with { arena in
            let paths = unsafe Self.lent([self], by: arena)
            let count = unsafe vector_marks(paths, pattern, stations, stations.count, nil)
            return unsafe Array(unsafeUninitializedCapacity: count) { buffer, filled in filled = unsafe vector_marks(paths, pattern, stations, stations.count, buffer.baseAddress) }
        }
    }

    public func marked(with figures: [Self], by pattern: vector_pattern, stations: [vector_pattern_station] = []) throws(RenderingError) -> [Self] {
        try VectorPenLine.made(from: [[self], figures]) { arena, paths, storage, size, refusal in
            unsafe vector_paths_pattern(paths, paths + 1, arena.value(pattern), stations, stations.count, storage, size, refusal)
        }.map(\.path)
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

@MemberwiseInit(.public) public struct VectorStrokeStyle: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Control: Equatable, Sendable {
        public var target: vector_target
        public var driver: vector_driver
        public var lane: field_lane = .x
        public var response: FieldResponse = FieldResponse()
        public var draw: UInt32 = 0
        public var bothSides: Bool = false

        public static func width(by driver: vector_driver, lane: field_lane = .x, response: FieldResponse = FieldResponse()) -> Self {
            Self(target: .left, driver: driver, lane: lane, response: response, bothSides: true)
        }

        @unsafe fileprivate func record(in arena: RecordArena) -> field_control {
            unsafe field_control(
                response: response.record(in: arena), field: driver.rawValue, lane: lane, reach: .strand, lanes: target == .left && bothSides ? 2 : 1, offset: target.rawValue, mask: 0,
                scalar: parameter_scalar_float32, rows: 0, row: draw, least: 0, most: 0)
        }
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
    public var taper: SIMD2<Float> = .zero
    public var bristles: SIMD2<Float> = .zero
    public var stations: [vector_station] = []
    public var space: vector_unit = .user

    fileprivate var tip: vector_tip { vector_tip(offset: offset, nib: nib, taper: taper, bristles: bristles) }

    public func following(_ controls: [Control], along samples: [vector_pen_sample] = []) -> Self {
        RecordArena.with { arena in
            let rows = unsafe controls.map { control in unsafe control.record(in: arena) }
            let count = unsafe vector_controls(tip, samples, samples.count, rows, rows.count, nil)
            var style = self
            style.stations = unsafe Array(unsafeUninitializedCapacity: count) { buffer, filled in filled = unsafe vector_controls(tip, samples, samples.count, rows, rows.count, buffer.baseAddress) }
            return style
        }
    }

    package func scaled(by factor: Float) -> Self {
        var style = self
        (style.dashes, style.dashPhase, style.dashFade) = (dashes.map { length in length * factor }, dashPhase * factor, dashFade * factor)
        (style.offset, style.start, style.end) = (offset * factor, start.scaled(by: factor), end.scaled(by: factor))
        (style.taper, style.bristles) = (taper * factor, bristles * factor)
        style.stations = stations.map { station in
            let tip = station.tip
            return station.with { row in (row.tip.offset, row.tip.taper, row.tip.bristles) = (tip.offset * factor, tip.taper * factor, tip.bristles * factor) }
        }
        return style
    }
}

extension VectorStrokeStyle: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { VectorStroke(width: 1, style: self).record().refusals + stations.refusals } }

@MemberwiseInit(.public) public struct VectorStroke: Equatable, Sendable {
    public var width: Float
    public var style: VectorStrokeStyle = .standard

    public func margin(in viewport: SIMD2<Float>) -> Float { vector_stroke_margin(record(), viewport) }

    static func columns(of strokes: [Self]) -> (records: [vector_stroke], dashes: [Float], stations: [vector_station]) {
        let firsts = zip(strokes.map(\.style.dashes.count).offsets, strokes.map(\.style.stations.count).offsets)
        let records = zip(strokes, firsts).map { stroke, first in stroke.record(firstDash: first.0, firstStation: first.1) }
        return (records, strokes.flatMap(\.style.dashes), strokes.flatMap { stroke in stroke.style.stations.sorted { one, other in one.position < other.position } })
    }

    fileprivate func record(firstDash: Int = 0, firstStation: Int = 0) -> vector_stroke {
        unsafe vector_stroke(
            width: width, miter_limit: style.miterLimit, tip: style.tip, start: style.start, end: style.end, dash_phase: style.dashPhase, dash_fade: style.dashFade,
            first_dash: UInt32(clamping: firstDash), dash_count: UInt32(clamping: style.dashes.count), dash_fit: style.fitsDashes ? 1 : 0, first_station: UInt32(clamping: firstStation),
            station_count: UInt32(clamping: style.stations.count), join: style.join, unit: style.space, excursion: vector_stroke_excursion(width, style.stations, style.stations.count))
    }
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

    package var endpoints: (start: SIMD2<Float>, end: SIMD2<Float>) {
        switch self {
        case .line(let start, let end), .quadratic(let start, _, let end), .cubic(let start, _, _, let end): (start, end)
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

    package static func area(of contours: [[Self]]) -> Double {
        func cross(_ lhs: SIMD2<Float>, _ rhs: SIMD2<Float>) -> Double { Double(lhs.x) * Double(rhs.y) - Double(lhs.y) * Double(rhs.x) }
        let signed = contours.joined().lazy.filter(\.isFinite).reduce(0.0) { sum, segment in
            switch segment {
            case .line(let a, let b): return sum + cross(a, b) / 2
            case .quadratic(let a, let b, let c): return sum + (2 * (cross(a, b) + cross(b, c)) + cross(a, c)) / 6
            case .cubic(let a, let b, let c, let d):
                let sides = cross(a, b) + cross(c, d)
                let middle = cross(a, c) + cross(b, c) + cross(b, d)
                return sum + (6 * sides + 3 * middle + cross(a, d)) / 20
            }
        }
        return abs(signed)
    }

    package func quadratics(within tolerance: Float, depth: Int = 12) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let error = 432 * Double(tolerance) * Double(tolerance)
        func pieces(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>, depth: Int) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
            let thirdDifference: SIMD2<Double> = (d - a) - 3 * (c - b)
            let control = SIMD2<Float>((3 * (b + c) - (a + d)) / 4)
            let (ab, bc, cd): (SIMD2<Double>, SIMD2<Double>, SIMD2<Double>) = ((a + b) / 2, (b + c) / 2, (c + d) / 2)
            let (first, second) = ((ab + bc) / 2, (bc + cd) / 2)
            let middle = (first + second) / 2
            return switch (depth <= 0 || simd_length_squared(thirdDifference) <= error, control.isFinite) {
            case (true, true): [(SIMD2(a), control, SIMD2(d))]
            case (true, false): [(SIMD2(a), SIMD2((a + 3 * b) / 4), SIMD2(middle)), (SIMD2(middle), SIMD2((3 * c + d) / 4), SIMD2(d))]
            case (false, _): pieces(a, ab, first, middle, depth: depth - 1) + pieces(middle, second, cd, d, depth: depth - 1)
            }
        }
        return switch self {
        case _ where !isFinite || !tolerance.isFinite || tolerance <= 0: []
        case .line(let start, let end): [(start, 0.5 * start + 0.5 * end, end)]
        case .quadratic(let start, let control, let end): [(start, control, end)]
        case .cubic(let a, let b, let c, let d): pieces(SIMD2(a), SIMD2(b), SIMD2(c), SIMD2(d), depth: depth)
        }
    }

    public static func monotonicQuadratics(from start: SIMD2<Float>, control: SIMD2<Float>, to end: SIMD2<Float>) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let (a, b, c) = (SIMD2<Double>(start), SIMD2<Double>(control), SIMD2<Double>(end))
        let (incoming, outgoing): (SIMD2<Double>, SIMD2<Double>) = (b - a, c - b)
        let turns: SIMD2<Double> = incoming / (incoming - outgoing)
        func isInside(_ turn: Double) -> Bool { turn > 0 && turn < 1 }
        let inner: [Double] = [turns.x, turns.y].filter(isInside)
        let stops: [Double] = [0] + inner.sorted().uniqued() + [1]
        func mixed(_ first: SIMD2<Double>, _ last: SIMD2<Double>, _ share: Double) -> SIMD2<Double> { (1 - share) * first + share * last }
        func blossom(_ u: Double, _ v: Double) -> SIMD2<Float> { SIMD2(mixed(mixed(a, b, u), mixed(b, c, u), v)) }
        return a.isFinite && b.isFinite && c.isFinite ? stops.adjacentPairs().map { first, last in (blossom(first, first), blossom(first, last), blossom(last, last)) } : []
    }

    // --- [CONTOURS]

    public static func contours(of path: CGPath, transform: CGAffineTransform = .identity, closingOpenSubpaths: Bool = false) -> [[Self]] {
        struct Pen {
            let closesOpenSubpaths: Bool
            var contours: [[VectorSegment]] = []
            var drawn: [VectorSegment] = []
            var start = SIMD2<Float>.zero

            mutating func add(_ verb: vector_verb, _ points: [SIMD2<Float>]) {
                let place = drawn.last?.endpoints.end ?? start
                switch verb {
                case .move:
                    lift(closing: closesOpenSubpaths)
                    start = points[0]
                case .line: drawn.append(.line(place, points[0]))
                case .quadratic, .conic: drawn.append(.quadratic(place, points[0], points[1]))
                case .cubic: drawn.append(.cubic(place, points[0], points[1], points[2]))
                case .close: lift(closing: true)
                }
            }

            mutating func lift(closing: Bool) {
                let end = drawn.last?.endpoints.end ?? start
                let seam: [VectorSegment] = closing && end != start ? [.line(end, start)] : []
                contours += drawn.isEmpty ? [] : [drawn + seam]
                drawn = []
            }
        }

        var pen = Pen(closesOpenSubpaths: closingOpenSubpaths)
        path.traverse(placedBy: transform) { verb, points in pen.add(verb, points) }
        pen.lift(closing: closingOpenSubpaths)
        return pen.contours
    }

    package static func places(along path: CGPath, every spacing: Float) -> [SIMD2<Float>] {
        contours(of: path.flattened(threshold: 0.25)).flatMap { contour -> [SIMD2<Float>] in
            let ends = contour.map(\.endpoints)
            let lengths = ends.map { ends in simd_distance(ends.start, ends.end) }.offsets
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

extension Sequence where Element: AdditiveArithmetic { var offsets: [Element] { reductions(.zero) { sum, next in sum + next } } }

extension CGPath {
    fileprivate func traverse(placedBy transform: CGAffineTransform, _ visit: (vector_verb, [SIMD2<Float>]) -> Void) {
        unsafe applyWithBlock { pointer in
            let element = unsafe pointer.pointee
            func met(_ verb: vector_verb) {
                let points = (0..<verb.pointCount).map { index in unsafe element.points[index].applying(transform) }
                visit(verb, points.map { point in SIMD2(Float(point.x), Float(point.y)) })
            }
            switch unsafe element.type {
            case .moveToPoint: met(.move)
            case .addLineToPoint: met(.line)
            case .addQuadCurveToPoint: met(.quadratic)
            case .addCurveToPoint: met(.cubic)
            case .closeSubpath: met(.close)
            @unknown default: break
            }
        }
    }
}

extension vector_load {
    public func stroke(at fullLoad: Float, unitsPerMillimeter: Float, along line: VectorPenLine, style: VectorStrokeStyle = .standard) -> VectorStroke {
        let width = vector_load_width(self, fullLoad)
        let start = fullLoad > 0 ? min(1, range.x / fullLoad) : 1
        let end = fullLoad > 0 ? max(start, min(1, range.y / fullLoad)) : 1
        let least = width > 0 ? hairline / width : 0
        let response = FieldResponse(knots: [.init(0, least), .init(start, least), .init(end, 1)], blend: .linear)
        return VectorStroke(width: width * unitsPerMillimeter, style: style.following([.width(by: .pressure, response: response)], along: line.samples))
    }
}

extension vector_end {
    public static let round = Self(cap: .round)
    public static let butt = Self(cap: .butt)

    public init(cap: vector_cap, reach: Float = 0, stray: Float = 0, arrow: SIMD2<Float> = .zero, arrowLean: Float = 0) {
        self.init(cap: cap, reach: reach, stray: stray, arrow: arrow, arrow_lean: arrowLean)
    }

    fileprivate func scaled(by factor: Float) -> Self { Self(cap: cap, reach: reach * factor, stray: stray, arrow: arrow * factor, arrowLean: arrow_lean) }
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
