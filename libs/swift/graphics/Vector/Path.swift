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
        path.traverse(placedBy: transform) { element, point in
            switch element {
            case .moveToPoint: move(to: point(0))
            case .addLineToPoint: addLine(to: point(0))
            case .addQuadCurveToPoint: addQuadCurve(to: point(1), control: point(0))
            case .addCurveToPoint: addCurve(to: point(2), control1: point(0), control2: point(1))
            case .closeSubpath: closeSubpath()
            @unknown default: break
            }
        }
    }

    public init(_ segments: [VectorSegment], closed: Bool? = nil) { self.init(contours: CollectionOfOne(segments), closed: closed) }

    public init(contours: some Sequence<some Collection<VectorSegment>>, closed: Bool? = nil) {
        let runs = contours.lazy.flatMap { contour in contour.lazy.chunked { previous, next in previous.endpoints.end == next.endpoints.start } }
        runs.forEach { run in
            let start = run[run.startIndex].endpoints.start
            move(to: start)
            run.forEach { segment in
                switch segment {
                case .line(_, let end): addLine(to: end)
                case .quadratic(_, let control, let end): addQuadCurve(to: end, control: control)
                case .cubic(_, let first, let second, let end): addCurve(to: end, control1: first, control2: second)
                }
            }
            verbs += (closed ?? (points.last == start)) ? [.close] : []
        }
    }

    public consuming func applying(_ transform: CGAffineTransform) throws(RenderingError) -> Self {
        try RenderingError.require(transform.isFinite, .parameters)
        points = transform.isIdentity ? points : points.map { point in transform.placing(CGPoint(point)) }
        try RenderingError.require(isWellFormed, .parameters)
        return self
    }

    public func cgPath(transform: CGAffineTransform = .identity) -> CGPath? {
        let exact = transform.isFinite && (verbs.isEmpty || verbs.first == .move) && weights.allSatisfy { $0 == 1 }
        let placed = exact && !transform.isIdentity ? points.map { point in CGPoint(point).applying(transform) } : nil
        func draw() -> CGPath {
            func point(_ index: Int) -> CGPoint { placed?[index] ?? CGPoint(points[index]) }
            let path = CGMutablePath()
            let starts = verbs.lazy.reductions(0) { first, verb in first + verb.pointCount }
            zip(verbs, starts).forEach { verb, first in
                switch verb {
                case .move: path.move(to: point(first))
                case .line: path.addLine(to: point(first))
                case .quadratic, .conic: path.addQuadCurve(to: point(first + 1), control: point(first))
                case .cubic: path.addCurve(to: point(first + 2), control1: point(first), control2: point(first + 1))
                case .close: path.closeSubpath()
                }
            }
            return path
        }
        return exact && (placed?.allSatisfy { point in point.x.isFinite && point.y.isFinite } ?? points.allSatisfy(\.isFinite)) ? draw() : nil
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

    public mutating func closeSubpath() { verbs.append(.close) }

    public mutating func addEllipse(in rect: CGRect, clockwise: Bool = true, transform: CGAffineTransform = .identity) throws(RenderingError) {
        try RenderingError.require(!rect.isNull && !rect.isInfinite && transform.isFinite, .parameters)
        func point(_ x: CGFloat, _ y: CGFloat) -> SIMD2<Float> { transform.placing(CGPoint(x: x, y: y)) }
        let (first, last) = clockwise ? (rect.minY, rect.maxY) : (rect.maxY, rect.minY)
        let start = point(rect.maxX, rect.midY)
        let arcs: InlineArray<4, (control: SIMD2<Float>, end: SIMD2<Float>)> = [
            (point(rect.maxX, first), point(rect.midX, first)), (point(rect.minX, first), point(rect.minX, rect.midY)), (point(rect.minX, last), point(rect.midX, last)),
            (point(rect.maxX, last), start)
        ]
        try RenderingError.require(arcs.indices.allSatisfy { index in arcs[index].control.isFinite && arcs[index].end.isFinite }, .parameters)
        let weight = Float(0.5).squareRoot()
        move(to: start)
        arcs.indices.forEach { index in addConic(to: arcs[index].end, control: arcs[index].control, weight: weight) }
        closeSubpath()
    }

    private mutating func append<let count: Int>(_ verb: vector_verb, _ added: InlineArray<count, SIMD2<Float>>) {
        verbs.append(verb)
        added.indices.forEach { index in points.append(added[index]) }
    }

    // --- [GEOMETRY]

    public func area(rule: vector_fill_rule = .nonzero, flatness: Float = 0) throws(RenderingError) -> vector_area {
        try unsafe withPaths { paths throws(RenderingError) in
            var area = vector_area()
            _ = try unsafe RenderingError.written { refusal in unsafe vector_paths_areas(&paths, rule, flatness, &area, nil, 0, refusal) }
            try RenderingError.require(area.covered.isFinite && area.middle.isFinite && area.along.isFinite && area.size.isFinite, .parameters)
            return area
        }
    }

    public func outline() throws(RenderingError) -> (curves: [vector_curve], contours: [vector_contour]) {
        try RenderingError.require(points.allSatisfy(\.isFinite), .parameters)
        return try unsafe withPaths { paths throws(RenderingError) in
            let size = unsafe vector_paths_outline(paths, nil, nil, nil)
            switch size.curve_count {
            case 0:
                try RenderingError.require(verbs.allSatisfy { $0 == .move }, .parameters)
                return ([], [])
            default: break
            }
            var contours: [vector_contour] = []
            let curves = try unsafe [vector_curve](unsafeUninitializedCapacity: Int(size.curve_count)) { curves, curveCount throws(RenderingError) in
                contours = try unsafe [vector_contour](unsafeUninitializedCapacity: Int(size.contour_count)) { contours, contourCount throws(RenderingError) in
                    let written = unsafe vector_paths_outline(paths, curves.baseAddress, contours.baseAddress, nil)
                    try RenderingError.require(written.curve_count == size.curve_count && written.contour_count == size.contour_count, .unavailable(.plan))
                    (curveCount, contourCount) = (Int(written.curve_count), Int(written.contour_count))
                }
            }
            return (curves, contours)
        }
    }

    // --- [MARKS]

    public func placements(every spacing: Float) throws(RenderingError) -> [vector_mark] { try placements(vector_pattern().with { pattern in pattern.spacing = spacing }) }

    public func placements(_ pattern: vector_pattern, stations: [vector_pattern_station] = []) throws(RenderingError) -> [vector_mark] {
        try unsafe pattern.withStations(stations) { profile throws(RenderingError) in
            try unsafe withPaths { paths throws(RenderingError) in
                let marks = try unsafe [vector_mark] { output in unsafe vector_marks(paths, pattern, profile, stations.count, output) }
                try RenderingError.require(!marks.isEmpty || isWellFormed, .parameters)
                return marks
            }
        }
    }

    public func marked(with figures: [Self], by pattern: vector_pattern, stations: [vector_pattern_station] = []) throws(RenderingError) -> [Self] {
        try unsafe pattern.withStations(stations) { profile throws(RenderingError) in
            var pattern = pattern
            return try unsafe withPaths { paths throws(RenderingError) in
                try VectorPenLine.made(from: figures) { _, art, storage, size, refusal in unsafe vector_paths_pattern(&paths, art, &pattern, profile, stations.count, storage, size, refusal) }.map(
                    \.path)
            }
        }
    }

    // --- [ROWS]

    static func paths<Output>(
        _ rows: Span<vector_path>, verbs: Span<vector_verb>, points: Span<SIMD2<Float>>, weights: Span<Float>,
        transform: (Self, Int, Int) throws(RenderingError) -> Output = { (path: VectorPath, _: Int, _: Int) -> VectorPath in path }
    ) throws(RenderingError) -> [Output] {
        var (verb, point, weight) = (0, 0, 0)
        let paths = try rows.indices.map { index throws(RenderingError) in
            let row = rows[index]
            var path = Self()
            path.seed = row.seed
            path.verbs = try verbs.take(Int(row.verb_count), at: &verb)
            let counts = path.verbs.reduce((points: 0, weights: 0)) { counts, verb in (counts.points + verb.pointCount, counts.weights + (verb == .conic ? 1 : 0)) }
            path.points = try points.take(counts.points, at: &point)
            path.weights = try weights.take(counts.weights, at: &weight)
            try RenderingError.require(path.isWellFormed, .unavailable(.plan))
            return try transform(path, index, Int(row.sample_count))
        }
        try RenderingError.require(verb == verbs.count && point == points.count && weight == weights.count, .unavailable(.plan))
        return paths
    }

    private var isWellFormed: Bool { (verbs.isEmpty || verbs.first == .move) && points.allSatisfy(\.isFinite) && weights.allSatisfy { $0.isFinite && $0 > 0 } }
    private var row: vector_path { get throws(RenderingError) { vector_path(verb_count: try UInt32(rows: verbs.count), sample_count: 0, seed: seed) } }

    @unsafe func withPaths<Output>(_ body: (inout vector_paths) throws(RenderingError) -> Output) throws(RenderingError) -> Output {
        @unsafe func read(
            _ row: UnsafePointer<vector_path>, _ commands: UnsafePointer<vector_verb>, _ positions: UnsafePointer<SIMD2<Float>>, _ factors: UnsafePointer<Float>
        ) throws(RenderingError) -> Output {
            var paths = unsafe vector_paths(
                paths: row, path_count: 1, verbs: verbs.isEmpty ? nil : commands, verb_count: verbs.count, points: points.isEmpty ? nil : positions, point_count: points.count,
                weights: weights.isEmpty ? nil : factors, weight_count: weights.count, samples: nil, sample_count: 0)
            return try unsafe body(&paths)
        }
        var row = try self.row
        return try unsafe read(&row, verbs, points, weights)
    }

    @unsafe static func withPaths<Output>(_ paths: [Self], by arena: RecordArena, _ body: (inout vector_paths) throws(RenderingError) -> Output) throws(RenderingError) -> Output {
        switch paths.count {
        case 1: return try unsafe paths[0].withPaths(body)
        default:
            var group = try unsafe lent(paths, by: arena)
            return try unsafe body(&group)
        }
    }

    @unsafe static func lent(_ paths: [Self], by arena: RecordArena) throws(RenderingError) -> vector_paths {
        switch paths.count {
        case 0: return unsafe vector_paths()
        default: break
        }
        _ = try UInt32(rows: paths.count)
        let verbs = try unsafe arena.column(paths, \.verbs, limit: Int(UInt32.max))
        let rows = unsafe arena.rows(paths.count, of: vector_path.self)
        try paths.enumerated().forEach { index, path throws(RenderingError) in try unsafe rows.advanced(by: index).initialize(to: path.row) }
        let points = try unsafe arena.column(paths, \.points)
        let weights = try unsafe arena.column(paths, \.weights)
        return unsafe vector_paths(
            paths: UnsafePointer(rows), path_count: paths.count, verbs: verbs.baseAddress, verb_count: verbs.count, points: points.baseAddress, point_count: points.count, weights: weights.baseAddress,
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

        @unsafe fileprivate func record(in arena: RecordArena) throws(RenderingError) -> field_control {
            _ = try UInt32(rows: response.knots.count)
            try RenderingError.require(response.knots.allSatisfy { knot in knot.at.isFinite && knot.value.isFinite }, .parameters)
            let paired = bothSides && (target == .left || target == .right)
            return unsafe field_control(
                response: response.record(in: arena), field: driver.rawValue, lane: lane, reach: .strand, lanes: paired ? 2 : 1, offset: (paired ? .left : target).rawValue, mask: 0, scalar: .float32,
                rows: 0, row: draw, least: 0, most: 0)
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

    public init(lineCap: CGLineCap, lineJoin: CGLineJoin, miterLimit: CGFloat, dashes: [CGFloat] = [], dashPhase: CGFloat = 0, space: vector_unit = .user) {
        let cap = vector_end(cap: vector_cap(lineCap))
        self.init(start: cap, end: cap, join: vector_join(lineJoin), miterLimit: Float(miterLimit), dashes: dashes.map { length in Float(length) }, dashPhase: Float(dashPhase), space: space)
    }

    fileprivate var tip: vector_tip { vector_tip(offset: offset, nib: nib, taper: taper, bristles: bristles) }

    public func following(_ controls: [Control], along samples: [vector_pen_sample] = []) throws(RenderingError) -> Self {
        let readsValues = controls.contains { $0.driver == .values }
        try RenderingError.require(controls.isEmpty || samples.allSatisfy { sample in sample.hasFiniteInput && (!readsValues || sample.values.isFinite) }, .parameters)
        return try RecordArena.with { arena throws(RenderingError) in
            let rows = try unsafe controls.map { control throws(RenderingError) in try unsafe control.record(in: arena) }
            @unsafe func stations(_ hand: UnsafePointer<vector_pen_sample>, _ profile: UnsafePointer<field_control>) throws(RenderingError) -> [vector_station] {
                try unsafe Array { output in unsafe vector_controls(tip, samples.isEmpty ? nil : hand, samples.count, profile, rows.count, output) }
            }
            var style = self
            style.stations = try unsafe controls.isEmpty ? [] : stations(samples, rows)
            return style
        }
    }

    public func scaled(by factor: Float) -> Self {
        func scale(_ station: vector_station) -> vector_station {
            let tip = station.tip
            return station.with { row in (row.tip.offset, row.tip.taper, row.tip.bristles) = (tip.offset * factor, tip.taper * factor, tip.bristles * factor) }
        }
        return factor == 1
            ? self
            : Self(
                start: start.scaled(by: factor), end: end.scaled(by: factor), nib: nib, join: join, miterLimit: miterLimit, dashes: dashes.map { $0 * factor }, dashPhase: dashPhase * factor,
                dashFade: dashFade * factor, fitsDashes: fitsDashes, offset: offset * factor, taper: taper * factor, bristles: bristles * factor, stations: stations.map(scale), space: space)
    }
}

extension VectorStrokeStyle: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { VectorStroke(width: 1, style: self).refusals } }

@MemberwiseInit(.public) public struct VectorStroke: Equatable, Ranged, Sendable {
    public var width: Float
    public var style: VectorStrokeStyle = .standard

    public func margin(in viewport: SIMD2<Float>) throws(RenderingError) -> Float {
        let margin = vector_stroke_margin(try placed(), viewport)
        try RenderingError.require(margin.isFinite, .parameters)
        return margin
    }

    public func refusals(in _: Void) -> [RenderingError.Refusal] { record().refusals + style.stations.refusals }

    static func columns(of strokes: [Self]) throws(RenderingError) -> (records: [vector_stroke], dashes: [Float], stations: [vector_station]) {
        var dashes: [Float] = []
        var stations: [vector_station] = []
        let records = try strokes.enumerated().map { row, stroke throws(RenderingError) in
            let record = try stroke.placed(firstDash: dashes.count, firstStation: stations.count, row: row)
            dashes += stroke.style.dashes
            stations += stroke.style.stations.ordered(by: \.position)
            return record
        }
        return (records, dashes, stations)
    }

    func placed(firstDash: Int = 0, firstStation: Int = 0, row: Int = 0) throws(RenderingError) -> vector_stroke {
        let firstDash = try UInt32(rows: firstDash, adding: style.dashes.count, at: "strokes.first_dash[\(row)]")
        let firstStation = try UInt32(rows: firstStation, adding: style.stations.count, at: "strokes.first_station[\(row)]")
        try RenderingError.require(
            style.dashes.count <= vector_dash_limit, .refused(.init(Double(style.dashes.count), outside: 0...Double(vector_dash_limit), at: "strokes.dash_count[\(row)]", titled: "Dashes", row: row)))
        var placed = record(firstDash: firstDash, firstStation: firstStation)
        try RenderingError.require(none: placed.refusals)
        try RenderingError.require(none: style.stations.refusals)
        try RenderingError.require(width.isFinite && style.dashPhase.isFinite && style.dashFade.isFinite && style.dashes.allSatisfy(\.isFinite), .parameters)
        try RenderingError.require(style.start.reach.isFinite && style.start.arrow.isFinite && style.end.reach.isFinite && style.end.arrow.isFinite, .parameters)
        try RenderingError.require(
            style.tip.isFinite && style.stations.allSatisfy { station in station.position.isFinite && station.left.isFinite && station.right.isFinite && station.tip.isFinite }, .parameters)
        placed.excursion = unsafe vector_stroke_excursion(width, style.stations, style.stations.count)
        try RenderingError.require(placed.excursion.isFinite, .parameters)
        return placed
    }

    private func record(firstDash: UInt32 = 0, firstStation: UInt32 = 0) -> vector_stroke {
        vector_stroke(
            width: width, miter_limit: style.miterLimit, tip: style.tip, start: style.start, end: style.end, dash_phase: style.dashPhase, dash_fade: style.dashFade, first_dash: firstDash,
            dash_count: UInt32(clamping: style.dashes.count), dash_fit: style.fitsDashes ? 1 : 0, first_station: firstStation, station_count: UInt32(clamping: style.stations.count), join: style.join,
            unit: style.space, excursion: 0)
    }
}

public enum VectorSegment: Hashable, Sendable {
    case line(SIMD2<Float>, SIMD2<Float>)
    case quadratic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
    case cubic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
}

extension VectorSegment {
    public var isFinite: Bool {
        switch self {
        case .line(let start, let end): start.isFinite && end.isFinite
        case .quadratic(let start, let control, let end): start.isFinite && control.isFinite && end.isFinite
        case .cubic(let start, let first, let second, let end): start.isFinite && first.isFinite && second.isFinite && end.isFinite
        }
    }

    public var endpoints: (start: SIMD2<Float>, end: SIMD2<Float>) {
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
        func mixed(_ first: SIMD2<Double>, _ last: SIMD2<Double>, _ share: Double) -> SIMD2<Double> { simd_mix(first, last, SIMD2(repeating: share)) }
        func blossom(_ u: Double, _ v: Double) -> SIMD2<Float> { SIMD2(mixed(mixed(a, b, u), mixed(b, c, u), v)) }
        func arc(_ first: Double, _ last: Double) -> (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) { (blossom(first, first), blossom(first, last), blossom(last, last)) }
        switch (isInside(turns.x), isInside(turns.y)) {
        case _ where !a.isFinite || !b.isFinite || !c.isFinite: return []
        case (true, true) where turns.x != turns.y:
            let (first, last) = (min(turns.x, turns.y), max(turns.x, turns.y))
            return [arc(0, first), arc(first, last), arc(last, 1)]
        case (true, _): return [arc(0, turns.x), arc(turns.x, 1)]
        case (_, true): return [arc(0, turns.y), arc(turns.y, 1)]
        default: return [(start, control, end)]
        }
    }

    public static func area(of contours: [[Self]]) -> Double {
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

    public func quadratics(within tolerance: Float, depth: Int = 12) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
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
        var contours: [[Self]] = []
        var drawn: [Self] = []
        var start = SIMD2<Float>.zero
        func lift(closing: Bool) {
            switch drawn.last?.endpoints.end {
            case nil: return
            case let end? where closing && end != start: drawn.append(.line(end, start))
            default: break
            }
            contours.append(exchange(&drawn, with: []))
        }
        path.traverse(placedBy: transform) { element, point in
            let place = drawn.last?.endpoints.end ?? start
            switch element {
            case .moveToPoint:
                lift(closing: closingOpenSubpaths)
                start = point(0)
            case .addLineToPoint: drawn.append(.line(place, point(0)))
            case .addQuadCurveToPoint: drawn.append(.quadratic(place, point(0), point(1)))
            case .addCurveToPoint: drawn.append(.cubic(place, point(0), point(1), point(2)))
            case .closeSubpath: lift(closing: true)
            @unknown default: break
            }
        }
        lift(closing: closingOpenSubpaths)
        return contours
    }

    public static func places(along path: CGPath, every spacing: Float, tolerance: CGFloat = 0.25, maximumSteps: Int = 1 << 16) -> [SIMD2<Float>] {
        let valid = spacing.isFinite && tolerance.isFinite && tolerance > 0
        return valid
            ? contours(of: path.flattened(threshold: tolerance)).flatMap { contour -> [SIMD2<Float>] in
                let ends = contour.lazy.map(\.endpoints)
                let lengths = contour.reductions(0.0) { total, segment in
                    let (start, end) = segment.endpoints
                    return total + simd_distance(SIMD2<Double>(start), SIMD2<Double>(end))
                }
                let whole = lengths.last ?? 0
                let stated = whole.isFinite && spacing > 0 ? (whole / Double(spacing)).rounded() : 1
                let steps = min(max(1, Int(exactly: stated) ?? maximumSteps), max(1, maximumSteps))
                let last = ends.first?.start == ends.last?.end ? steps - 1 : steps
                return whole.isFinite && last < Int.max / MemoryLayout<SIMD2<Float>>.stride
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
    init(rows count: Int, adding extra: Int = 0, at place: @autoclosure () -> String? = nil) throws(RenderingError) {
        let (end, overflow) = count.addingReportingOverflow(extra)
        try RenderingError.require(!overflow && count >= 0 && extra >= 0, .parameters)
        let limit = Int(clamping: Self.max)
        try RenderingError.require(
            Self(exactly: end) != nil,
            place().map { path in RenderingError.refused(.init(Double(end), outside: 0...Double(limit), at: path, titled: "Column offset")) } ?? .unmet(.capacity(end, limit: limit)))
        self.init(count)
    }
}

extension Array where Element: BitwiseCopyable {
    fileprivate func ordered(by position: KeyPath<Element, Float>) -> Self {
        let inOrder = adjacentPairs().allSatisfy { first, second in first[keyPath: position] <= second[keyPath: position] }
        return inOrder ? self : sorted { first, second in first[keyPath: position] < second[keyPath: position] }
    }

    @unsafe fileprivate init(writing write: (UnsafeMutablePointer<Element>?) -> Int) throws(RenderingError) {
        let count = write(nil)
        _ = try UInt32(rows: count)
        try RenderingError.require(count <= Int.max / MemoryLayout<Element>.stride, .parameters)
        self =
            try unsafe count == 0
            ? []
            : Array(unsafeUninitializedCapacity: count) { rows, filled throws(RenderingError) in
                let written = unsafe write(rows.baseAddress)
                try RenderingError.require(written == count, .unavailable(.plan))
                filled = written
            }
    }
}

extension Span where Element: Copyable {
    func take(_ size: Int, at first: inout Int) throws(RenderingError) -> [Element] {
        try RenderingError.require(first >= 0 && first <= count && size >= 0 && size <= count - first, .unavailable(.plan))
        defer { first += size }
        return extracting(first..<(first + size)).withUnsafeBufferPointer { rows in unsafe Array(rows) }
    }
}

extension RecordArena {
    @unsafe func column<Source, Row: BitwiseCopyable>(_ sources: [Source], _ key: KeyPath<Source, [Row]>, limit: Int = .max) throws(RenderingError) -> UnsafeBufferPointer<Row> {
        let total = sources.reduce(Int128.zero) { total, source in total + Int128(source[keyPath: key].count) }
        try RenderingError.require(total <= Int.max / MemoryLayout<Row>.stride, .parameters)
        let count = Int(total)
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        let start: UnsafeMutablePointer<Row>? = unsafe count == 0 ? nil : rows(count)
        var output = unsafe UnsafeMutableBufferPointer(start: start, count: count)
        sources.forEach { source in
            let written = unsafe output.initialize(fromContentsOf: source[keyPath: key])
            unsafe output = UnsafeMutableBufferPointer(rebasing: output.dropFirst(written))
        }
        return unsafe UnsafeBufferPointer(start: start, count: count)
    }
}

extension CGPoint { fileprivate init(_ point: SIMD2<Float>) { self.init(x: CGFloat(point.x), y: CGFloat(point.y)) } }

extension CGAffineTransform {
    fileprivate var isFinite: Bool { a.isFinite && b.isFinite && c.isFinite && d.isFinite && tx.isFinite && ty.isFinite }

    fileprivate func placing(_ point: CGPoint) -> SIMD2<Float> {
        let placed = point.applying(self)
        return SIMD2(Float(placed.x), Float(placed.y))
    }
}

extension CGPath {
    fileprivate func traverse(placedBy transform: CGAffineTransform, _ visit: (CGPathElementType, (Int) -> SIMD2<Float>) -> Void) {
        unsafe applyWithBlock { pointer in
            let element = unsafe pointer.pointee
            unsafe visit(element.type) { index in unsafe transform.placing(element.points[index]) }
        }
    }
}

extension vector_load {
    public func stroke(at fullLoad: Float, unitsPerMillimeter: Float, along line: VectorPenLine, style: VectorStrokeStyle = .standard) throws(RenderingError) -> VectorStroke {
        try RenderingError.require(fullLoad.isFinite && unitsPerMillimeter.isFinite && hairline.isFinite && opening.isFinite && range.isFinite, .parameters)
        let width = vector_load_width(self, fullLoad)
        let scaled = width * unitsPerMillimeter
        try RenderingError.require(scaled.isFinite, .parameters)
        let start = fullLoad > 0 ? min(1, range.x / fullLoad) : 1
        let end = fullLoad > 0 ? max(start, min(1, range.y / fullLoad)) : 1
        let least = width > 0 ? hairline / width : 0
        let response = FieldResponse(knots: [.init(0, least), .init(start, least), .init(end, 1)], blend: .linear)
        return VectorStroke(width: scaled, style: try style.following([.width(by: .pressure, response: response)], along: line.samples))
    }
}

extension vector_tip { fileprivate var isFinite: Bool { offset.isFinite && nib.flattening.isFinite && nib.angle.isFinite && taper.isFinite && bristles.isFinite } }

extension vector_pattern {
    @unsafe fileprivate func withStations<Result>(
        _ stations: [vector_pattern_station], _ body: (UnsafePointer<vector_pattern_station>?) throws(RenderingError) -> Result
    ) throws(RenderingError) -> Result {
        try RenderingError.require(spacing.isFinite && scatter.isFinite && turn.isFinite && angle.isFinite && flatness.isFinite && stretch.isFinite && up.isFinite, .parameters)
        try RenderingError.require(
            stations.allSatisfy { station in station.position.isFinite && station.size.isFinite && station.spacing.isFinite && station.scatter.isFinite && station.turn.isFinite }, .parameters)
        return try stations.ordered(by: \.position).withUnsafeBufferPointer { rows throws(RenderingError) in try unsafe body(rows.isEmpty ? nil : rows.baseAddress) }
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
