internal import Algorithms
internal import Containers
public import CoreGraphics
internal import Encoding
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

    public init(_ path: CGPath, transform: CGAffineTransform = .identity) {
        path.traverse(placedBy: transform) { verb, point in
            verbs.append(verb)
            (0..<verb.pointCount).forEach { index in points.append(point(index)) }
        }
    }

    public init(_ segments: [VectorSegment]) { self.init(contours: segments.chunked { previous, next in previous.endpoints.end == next.endpoints.start }) }

    init(contours: some Sequence<some BidirectionalCollection<VectorSegment>>) {
        contours.lazy.filter { contour in !contour.isEmpty }.forEach { contour in
            contour.first.map { segment in move(to: segment.endpoints.start) }
            contour.forEach { segment in
                switch segment {
                case .line(_, let end): addLine(to: end)
                case .quadratic(_, let control, let end): addQuadCurve(to: end, control: control)
                case .cubic(_, let first, let second, let end): addCurve(to: end, control1: first, control2: second)
                }
            }
            verbs += contour.last?.endpoints.end == contour.first?.endpoints.start ? [.close] : []
        }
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

    // --- [MARKS]

    public func placements(every spacing: Float) throws(RenderingError) -> [vector_mark] { try placements(vector_pattern().with { pattern in pattern.spacing = spacing }) }

    public func placements(_ pattern: vector_pattern, stations: [vector_pattern_station] = []) throws(RenderingError) -> [vector_mark] {
        try RecordArena.with { arena throws(RenderingError) in
            let paths = try unsafe Self.lent([self], by: arena)
            return try unsafe Array { output in unsafe vector_marks(paths, pattern, stations, stations.count, output) }
        }
    }

    public func marked(with figures: [Self], by pattern: vector_pattern, stations: [vector_pattern_station] = []) throws(RenderingError) -> [Self] {
        try VectorPenLine.made(from: [[self], figures]) { arena, paths, storage, size, refusal in
            unsafe vector_paths_pattern(paths, paths + 1, arena.value(pattern), stations, stations.count, storage, size, refusal)
        }.map(\.path)
    }

    // --- [ROWS]

    static func paths(_ rows: Span<vector_path>, verbs: Span<vector_verb>, points: Span<SIMD2<Float>>, weights: Span<Float>) throws(RenderingError) -> [Self] {
        var (verb, point, weight) = (0, 0, 0)
        let paths = try rows.indices.map { index throws(RenderingError) in
            let row = rows[index]
            var path = Self()
            path.seed = row.seed
            path.verbs = try verbs.take(Int(row.verb_count), at: &verb)
            path.points = try points.take(path.verbs.reduce(0) { total, verb in total + verb.pointCount }, at: &point)
            path.weights = try weights.take(path.verbs.count { verb in verb == .conic }, at: &weight)
            try RenderingError.require(path.weights.allSatisfy { weight in weight.isFinite && weight > 0 }, .unavailable(.plan))
            return path
        }
        try RenderingError.require(verb == verbs.count && point == points.count && weight == weights.count, .unavailable(.plan))
        return paths
    }

    @unsafe static func lent(_ paths: [Self], by arena: RecordArena) throws(RenderingError) -> vector_paths {
        let rows = try paths.map { path throws(RenderingError) in vector_path(verb_count: try UInt32(rows: path.verbs.count), sample_count: 0, seed: path.seed) }
        let verbs = try unsafe arena.column(paths, \.verbs)
        let points = try unsafe arena.column(paths, \.points)
        let weights = try unsafe arena.column(paths, \.weights)
        return unsafe vector_paths(
            paths: arena.buffer(rows), path_count: rows.count, verbs: verbs.baseAddress, verb_count: verbs.count, points: points.baseAddress, point_count: points.count, weights: weights.baseAddress,
            weight_count: weights.count, samples: nil, sample_count: 0)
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
                scalar: .float32, rows: 0, row: draw, least: 0, most: 0)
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

    public func following(_ controls: [Control], along samples: [vector_pen_sample] = []) throws(RenderingError) -> Self {
        try RecordArena.with { arena throws(RenderingError) in
            let rows = try unsafe controls.map { control throws(RenderingError) in
                _ = try UInt32(rows: control.response.knots.count)
                return unsafe control.record(in: arena)
            }
            var style = self
            style.stations = try unsafe Array { output in unsafe vector_controls(tip, samples, samples.count, rows, rows.count, output) }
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

    public func margin(in viewport: SIMD2<Float>) throws(RenderingError) -> Float { vector_stroke_margin(try placed(), viewport) }

    static func columns(of strokes: [Self]) throws(RenderingError) -> (records: [vector_stroke], dashes: [Float], stations: [vector_station]) {
        var dashes: [Float] = []
        var stations: [vector_station] = []
        let records = try strokes.enumerated().map { row, stroke throws(RenderingError) in
            let record = try stroke.placed(firstDash: dashes.count, firstStation: stations.count, row: row)
            dashes += stroke.style.dashes
            stations += stroke.style.stations.sorted { one, other in one.position < other.position }
            return record
        }
        return (records, dashes, stations)
    }

    private func placed(firstDash: Int = 0, firstStation: Int = 0, row: Int = 0) throws(RenderingError) -> vector_stroke {
        let firstDash = try UInt32(rows: firstDash, adding: style.dashes.count)
        let firstStation = try UInt32(rows: firstStation, adding: style.stations.count)
        try RenderingError.require(
            style.dashes.count <= vector_dash_limit, .refused(.init(Double(style.dashes.count), outside: 0...Double(vector_dash_limit), at: "strokes.dash_count[\(row)]", titled: "Dashes", row: row)))
        let placed = record(firstDash: firstDash, firstStation: firstStation)
        try RenderingError.require(none: placed.refusals)
        try RenderingError.require(none: style.stations.refusals)
        return placed
    }

    fileprivate func record(firstDash: UInt32 = 0, firstStation: UInt32 = 0) -> vector_stroke {
        unsafe vector_stroke(
            width: width, miter_limit: style.miterLimit, tip: style.tip, start: style.start, end: style.end, dash_phase: style.dashPhase, dash_fade: style.dashFade, first_dash: firstDash,
            dash_count: UInt32(exactly: style.dashes.count) ?? .max, dash_fit: style.fitsDashes ? 1 : 0, first_station: firstStation, station_count: UInt32(exactly: style.stations.count) ?? .max,
            join: style.join, unit: style.space, excursion: vector_stroke_excursion(width, style.stations, style.stations.count))
    }
}

public enum VectorSegment: Hashable, Sendable {
    case line(SIMD2<Float>, SIMD2<Float>)
    case quadratic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
    case cubic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
}

extension VectorSegment {
    package var isFinite: Bool {
        switch self {
        case .line(let start, let end): start.isFinite && end.isFinite
        case .quadratic(let start, let control, let end): start.isFinite && control.isFinite && end.isFinite
        case .cubic(let start, let first, let second, let end): start.isFinite && first.isFinite && second.isFinite && end.isFinite
        }
    }

    package var endpoints: (start: SIMD2<Float>, end: SIMD2<Float>) {
        switch self {
        case .line(let start, let end), .quadratic(let start, _, let end), .cubic(let start, _, _, let end): (start, end)
        }
    }

    // --- [CURVES]

    public static func monotonicQuadratics(from start: SIMD2<Float>, control: SIMD2<Float>, to end: SIMD2<Float>) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let (a, b, c) = (SIMD2<Double>(start), SIMD2<Double>(control), SIMD2<Double>(end))
        let (incoming, outgoing): (SIMD2<Double>, SIMD2<Double>) = (b - a, c - b)
        let turns: SIMD2<Double> = incoming / (incoming - outgoing)
        func isInside(_ turn: Double) -> Bool { turn > 0 && turn < 1 }
        let inner: [Double] = [turns.x, turns.y].filter(isInside)
        let stops: [Double] = [0] + inner.sorted().uniqued() + [1]
        func mixed(_ first: SIMD2<Double>, _ last: SIMD2<Double>, _ share: Double) -> SIMD2<Double> { simd_mix(first, last, SIMD2(repeating: share)) }
        func blossom(_ u: Double, _ v: Double) -> SIMD2<Float> { SIMD2(mixed(mixed(a, b, u), mixed(b, c, u), v)) }
        return a.isFinite && b.isFinite && c.isFinite ? stops.adjacentPairs().map { first, last in (blossom(first, first), blossom(first, last), blossom(last, last)) } : []
    }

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
        var arcs: [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] = []
        func append(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>, depth: Int) {
            let thirdDifference: SIMD2<Double> = (d - a) - 3 * (c - b)
            switch depth {
            case 1... where simd_length_squared(thirdDifference) > error:
                let (ab, bc, cd): (SIMD2<Double>, SIMD2<Double>, SIMD2<Double>) = ((a + b) / 2, (b + c) / 2, (c + d) / 2)
                let (first, second) = ((ab + bc) / 2, (bc + cd) / 2)
                let middle = (first + second) / 2
                append(a, ab, first, middle, depth: depth - 1)
                append(middle, second, cd, d, depth: depth - 1)
            default:
                let control = SIMD2<Float>((3 * (b + c) - (a + d)) / 4)
                switch control {
                case let point where point.isFinite: arcs.append((SIMD2(a), point, SIMD2(d)))
                default:
                    let left = (a + 3 * b) / 4
                    let right = (3 * c + d) / 4
                    let middle = SIMD2<Float>((left + right) / 2)
                    arcs.append((SIMD2(a), SIMD2(left), middle))
                    arcs.append((middle, SIMD2(right), SIMD2(d)))
                }
            }
        }
        switch self {
        case _ where !isFinite || !tolerance.isFinite || tolerance <= 0: return []
        case .line(let start, let end): return [(start, 0.5 * start + 0.5 * end, end)]
        case .quadratic(let start, let control, let end): return [(start, control, end)]
        case .cubic(let a, let b, let c, let d):
            append(SIMD2(a), SIMD2(b), SIMD2(c), SIMD2(d), depth: depth)
            return arcs
        }
    }

    // --- [PATHS]

    public static func contours(of path: CGPath, transform: CGAffineTransform = .identity, closingOpenSubpaths: Bool = false) -> [[Self]] {
        struct Pen {
            let closesOpenSubpaths: Bool
            var contours: [[VectorSegment]] = []
            var drawn: [VectorSegment] = []
            var start = SIMD2<Float>.zero

            mutating func add(_ verb: vector_verb, _ point: (Int) -> SIMD2<Float>) {
                let place = drawn.last?.endpoints.end ?? start
                switch verb {
                case .move:
                    lift(closing: closesOpenSubpaths)
                    start = point(0)
                case .line: drawn.append(.line(place, point(0)))
                case .quadratic, .conic: drawn.append(.quadratic(place, point(0), point(1)))
                case .cubic: drawn.append(.cubic(place, point(0), point(1), point(2)))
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

    package static func places(along path: CGPath, every spacing: Float, tolerance: CGFloat = 0.25, maximumSteps: Int = 1 << 16) -> [SIMD2<Float>] {
        let valid = spacing.isFinite && tolerance.isFinite && tolerance > 0
        return valid
            ? contours(of: path.flattened(threshold: tolerance)).flatMap { contour -> [SIMD2<Float>] in
                let ends = contour.map(\.endpoints)
                let lengths = ends.lazy.map { ends in simd_distance(SIMD2<Double>(ends.start), SIMD2<Double>(ends.end)) }.offsets
                let whole = lengths.last ?? 0
                let stated = whole.isFinite && spacing > 0 ? (whole / Double(spacing)).rounded() : 1
                let steps = min(max(1, Int(exactly: stated) ?? maximumSteps), max(1, maximumSteps))
                let last = ends.first?.start == ends.last?.end ? steps - 1 : steps
                return whole.isFinite
                    ? (0...last).map { step in
                        let along = whole * Double(step) / Double(steps)
                        let beyond = lengths.partitioningIndex { length in length > along }
                        let piece = min(max(0, beyond - 1), ends.count - 1)
                        let length = lengths[piece + 1] - lengths[piece]
                        let share = length > 0 ? (along - lengths[piece]) / length : 0
                        let segment = ends[piece]
                        return SIMD2<Float>(simd_mix(SIMD2<Double>(segment.start), SIMD2<Double>(segment.end), SIMD2(repeating: share)))
                    } : []
            } : []
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FixedWidthInteger where Self: UnsignedInteger {
    init(rows count: Int, adding extra: Int = 0) throws(RenderingError) {
        let (end, overflow) = count.addingReportingOverflow(extra)
        try RenderingError.require(!overflow && count >= 0 && extra >= 0, .parameters)
        try RenderingError.require(Self(exactly: end) != nil, .capacity(end, limit: Int(clamping: Self.max)))
        self.init(count)
    }
}

extension Array where Element: BitwiseCopyable {
    @unsafe fileprivate init(writing write: (UnsafeMutablePointer<Element>?) -> Int) throws(RenderingError) {
        let count = write(nil)
        _ = try UInt32(rows: count)
        try RenderingError.require(count <= Int.max / MemoryLayout<Element>.stride, .parameters)
        self = unsafe count == 0 ? [] : Array(unsafeUninitializedCapacity: count) { rows, filled in filled = unsafe write(rows.baseAddress) }
    }
}

extension Span where Element: Copyable {
    func take(_ size: Int, at first: inout Int) throws(RenderingError) -> [Element] {
        try RenderingError.require(size <= count - first, .unavailable(.plan))
        defer { first += size }
        return (first..<(first + size)).map { index in self[index] }
    }
}

extension RecordArena {
    @unsafe func column<Source, Row: BitwiseCopyable>(_ sources: [Source], _ key: KeyPath<Source, [Row]>) throws(RenderingError) -> UnsafeBufferPointer<Row> {
        let total = sources.reduce(Int128.zero) { total, source in total + Int128(source[keyPath: key].count) }
        try RenderingError.require(total <= Int.max / MemoryLayout<Row>.stride, .parameters)
        let count = Int(total)
        let start: UnsafeMutablePointer<Row>? = unsafe count == 0 ? nil : rows(count)
        var output = unsafe UnsafeMutableBufferPointer(start: start, count: count)
        sources.forEach { source in
            let written = unsafe output.initialize(fromContentsOf: source[keyPath: key])
            unsafe output = UnsafeMutableBufferPointer(rebasing: output.dropFirst(written))
        }
        return unsafe UnsafeBufferPointer(start: start, count: count)
    }
}

extension Sequence where Element: AdditiveArithmetic { var offsets: [Element] { reductions(.zero) { sum, next in sum + next } } }

extension CGPath {
    fileprivate func traverse(placedBy transform: CGAffineTransform, _ visit: (vector_verb, (Int) -> SIMD2<Float>) -> Void) {
        unsafe applyWithBlock { pointer in
            let element = unsafe pointer.pointee
            func point(_ index: Int) -> SIMD2<Float> {
                let placed = unsafe element.points[index].applying(transform)
                return SIMD2(Float(placed.x), Float(placed.y))
            }
            switch unsafe element.type {
            case .moveToPoint: visit(.move, point)
            case .addLineToPoint: visit(.line, point)
            case .addQuadCurveToPoint: visit(.quadratic, point)
            case .addCurveToPoint: visit(.cubic, point)
            case .closeSubpath: visit(.close, point)
            @unknown default: break
            }
        }
    }
}

extension vector_load {
    public func stroke(at fullLoad: Float, unitsPerMillimeter: Float, along line: VectorPenLine, style: VectorStrokeStyle = .standard) throws(RenderingError) -> VectorStroke {
        let width = vector_load_width(self, fullLoad)
        let start = fullLoad > 0 ? min(1, range.x / fullLoad) : 1
        let end = fullLoad > 0 ? max(start, min(1, range.y / fullLoad)) : 1
        let least = width > 0 ? hairline / width : 0
        let response = FieldResponse(knots: [.init(0, least), .init(start, least), .init(end, 1)], blend: .linear)
        return VectorStroke(width: width * unitsPerMillimeter, style: try style.following([.width(by: .pressure, response: response)], along: line.samples))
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
