internal import Algorithms
internal import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorLine: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Point: Equatable, Sendable {
        @Init(label: "_") public var place: SIMD2<Float>
        public var width: Float = 1
        public var values: SIMD4<Float> = .one
    }

    @MemberwiseInit(.public) public struct Pulses: Equatable, Sendable {
        public var color: SIMD4<Float>
        public var spacing: Float
        public var length: Float
        public var passed: Double = 0
        public var fade: Float = 1
    }

    @Init(label: "_") public var points: [Point]
    public var stroke: VectorStroke
    public var color: SIMD4<Float>
    public var medium: vector_medium? = nil
    public var lean: SIMD2<Float> = .zero
    public var shown: Float = 1
    public var tint: FieldResponse? = nil
    public var softness: Float = 0
    public var pulses: Pulses? = nil
}

private struct Pen {
    let path: Int
    let stroke: VectorRibbons.Stroke
    let color: SIMD4<Float>
    let lean: SIMD2<Float>
    let isColored: Bool

    var gathers: Bool { !isColored && (color.w < 1 || stroke.medium != nil) }
}

extension VectorLine {
    public init(
        _ line: VectorPenLine, width: Float, color: SIMD4<Float>, style: VectorStrokeStyle = .standard, controls: [VectorStrokeStyle.Control] = [.width(by: .pressure)], medium: vector_medium? = nil,
        pressed: (SIMD2<Float>) -> Float = { _ in 1 }
    ) {
        let leans = line.samples.map { sample -> SIMD2<Float> in
            let across: Float = cos(sample.altitude)
            return across * SIMD2<Float>(cos(sample.azimuth), sin(sample.azimuth))
        }
        let leaned = leans.reduce(SIMD2<Float>.zero) { sum, lean in sum + lean }
        self.init(
            line.samples.map { sample in Point(sample.place, width: pressed(sample.place)) },
            stroke: VectorStroke(width: width, style: controls.isEmpty ? style : style.following(controls, along: line.samples)), color: color, medium: medium,
            lean: leaned / Float(max(leans.count, 1)))
    }

    public static func points(along segment: VectorSegment, from first: Float = 1, to last: Float = 1, tolerance: Float = 0.25) -> [Point] {
        func placed(_ point: SIMD2<Float>) -> CGPoint { CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)) }
        let path = CGMutablePath()
        path.move(to: placed(segment.endpoints.start))
        switch segment {
        case .line(_, let end): path.addLine(to: placed(end))
        case .quadratic(_, let control, let end): path.addQuadCurve(to: placed(end), control: placed(control))
        case .cubic(_, let one, let other, let end): path.addCurve(to: placed(end), control1: placed(one), control2: placed(other))
        }
        let pieces = tolerance > 0 && tolerance.isFinite ? VectorSegment.contours(of: path.flattened(threshold: CGFloat(tolerance))).joined().map(\.endpoints) : []
        let places: [SIMD2<Float>] = pieces.prefix(1).map(\.start) + pieces.map(\.end)
        let lengths = places.adjacentPairs().map { one, other in simd_distance(one, other) }.offsets
        let whole = max(lengths.last ?? 0, .leastNormalMagnitude)
        return zip(places, lengths).map { place, length in
            let grown: Float = (last - first) * length / whole
            return Point(place, width: max(0, first + grown))
        }
    }

    public static func paths(along stations: [field_branch_station]) -> [[Point]] {
        func point(_ station: field_branch_station) -> Point { Point(SIMD2(station.position.x, station.position.y), width: 2 * station.radius) }
        return stations.indices.chunked { row, next in Int(stations[next].parent) == row + 1 }.map { path in
            let fork = Int(stations[path.lowerBound].parent)
            let parent: [field_branch_station] = fork > 0 ? [stations[fork - 1]] : []
            return (parent + stations[path]).map(point)
        }.filter { path in path.count > 1 }
    }

    var stations: [[(point: Point, distance: Float)]] {
        let runs = points.split { point in !point.isFinite }.map { run in run.chunked { one, other in one.place == other.place }.compactMap(\.last) }
        let lengths = runs.map { run in run.adjacentPairs().map { one, other -> Double in one.width.sign == .minus ? 0 : simd_distance(SIMD2<Double>(one.place), SIMD2<Double>(other.place)) } }
        let starts = lengths.map { run in run.reduce(0) { sum, length in sum + length } }.offsets
        let end: Double = shown <= 0 ? 0 : shown < 1 ? max(Double(shown) * (starts.last ?? 0), .leastNonzeroMagnitude) : .infinity
        return zip(runs, zip(starts, lengths)).map { run, measured -> [(point: Point, distance: Float)] in
            let placed = zip(run, measured.1.reductions(measured.0, +)).map { point, distance in (point: point, distance: distance) }
            let whole = placed.prefix { station in station.distance < end }
            let cut = zip(whole.suffix(1), placed.dropFirst(whole.count)).map { from, to in
                (point: from.point.mixed(with: to.point, by: Float((end - from.distance) / (to.distance - from.distance))), distance: end)
            }
            return (whole + cut).map { station in (point: station.point, distance: Float(station.distance)) }
        }.filter { run in !run.isEmpty }
    }

    private func joints(_ stations: [(point: Point, distance: Float)]) -> [vector_joint] {
        RecordArena.with { arena in
            let ramp = unsafe tint.map { response in unsafe response.record(in: arena) }
            return stations.map { station in
                let point = station.point
                let color = unsafe ramp.map { ramp in unsafe field_response_at(ramp, point.values) } ?? point.values
                return vector_joint(position: packed_float3(x: point.place.x, y: point.place.y, z: 0), width: point.width, values: color)
            }
        }
    }

    private func pens(on path: Int, isColored: Bool) -> [Pen] {
        let line = VectorRibbons.Stroke(width: stroke.width, style: stroke.style, softness: softness, medium: medium)
        let running = pulses.flatMap { pulses -> Pen? in
            let spacing = max(pulses.spacing, 1)
            let length = min(max(pulses.length, 0), spacing)
            var style = stroke.style
            (style.start, style.end, style.fitsDashes) = (.butt, .butt, false)
            (style.dashes, style.dashFade) = ([length, spacing - length], max(0, pulses.fade))
            style.dashPhase = length / 2 - Float(pulses.passed.truncatingRemainder(dividingBy: Double(spacing)))
            return length > 0 ? Pen(path: path, stroke: VectorRibbons.Stroke(width: stroke.width, style: style), color: pulses.color, lean: .zero, isColored: false) : nil
        }
        return [Pen(path: path, stroke: line, color: color, lean: lean, isColored: isColored)] + [running].compactMap(\.self)
    }

    public static func pass(
        _ lines: [Self], into target: any MTLTexture, page: vector_page = vector_page(), heights: (any MTLTexture)? = nil, load: MTLLoadAction = .load, graph: inout PassGraph
    ) throws(RenderingError) -> Pass {
        let drawn = lines.map { line in (line: line, runs: line.stations) }.filter { line in !line.runs.isEmpty }
        let joints = drawn.map { line in line.line.joints(line.runs.flatMap(\.self)) }
        let firsts = joints.map(\.count).offsets
        let paths = zip(joints, firsts).map { joints, first in vector_ribbon_path(first_joint: UInt32(first), joint_count: UInt32(joints.count), closed: 0) }
        let pens = drawn.enumerated().flatMap { path, entry in
            entry.line.pens(on: path, isColored: entry.line.tint != nil || entry.line.softness > 0 || joints[path].contains { joint in joint.values != .one })
        }
        let ribbons = pens.enumerated().flatMap { index, pen in
            let counts = drawn[pen.path].runs.map(\.count)
            return zip(counts, counts.offsets).map { count, first -> vector_ribbon in
                let (values, last, absent) = (joints[pen.path], first + count - 1, UInt32(vector_shape.absent_index))
                let start = vector_ribbon_end(piece: UInt32(first), share: 0, values: values[first].values)
                let end = vector_ribbon_end(piece: UInt32(max(last - 1, first)), share: count > 1 ? 1 : 0, values: values[last].values)
                return vector_ribbon(path: UInt32(pen.path), start: start, end: end, stroke: UInt32(index), beneath: absent, paint: UInt32(index), beneath_paint: absent, identity: 0, lean: pen.lean)
            }
        }
        let distances = drawn.flatMap { line in line.runs.joined().map(\.distance) }
        let joined = VectorRibbons.Joined(paths: .array(paths), joints: .array(joints.flatMap(\.self)), distances: .array(distances))
        var drawing = VectorRibbons(strokes: pens.map(\.stroke), paints: pens.map(\.color), joined: joined, view: vector_ribbon_view(over: SIMD2<Float>(target.extent)), page: page, heights: heights)
        let (columns, table) = try (drawing.columns(in: &graph), Pass.Argument.array(ribbons).uploaded(in: &graph))
        let groups = ribbons.indices.chunked { one, other in
            let (one, other) = (pens[Int(ribbons[one].stroke)], pens[Int(ribbons[other].stroke)])
            return (one.isColored, one.gathers) == (other.isColored, other.gathers)
        }
        let passes = try groups.enumerated().map { number, rows throws(RenderingError) in
            let pen = pens[Int(ribbons[rows.lowerBound].stroke)]
            (drawing.colored, drawing.gathers) = (pen.isColored, pen.gathers)
            let slice = VectorRibbons.Slice(ribbons: table, grid: .threadgroups(MTLSize(width: rows.upperBound, height: 1, depth: 1))) { row in
                (pieces: Int(ribbons[row].end.piece - ribbons[row].start.piece) + 1, stroke: Int(ribbons[row].stroke), beneath: nil)
            }
            return try drawing.passes([slice], from: rows.lowerBound, sharing: columns, into: target, load: number == 0 ? load : .load, label: "Lines", graph: &graph)
        }.flatMap(\.self)
        return .ordered(passes, into: target, load: load, label: "Lines")
    }
}

extension VectorLine.Point {
    fileprivate var isFinite: Bool { place.isFinite && width.isFinite && values.isFinite }

    fileprivate func mixed(with other: Self, by share: Float) -> Self {
        Self(simd_mix(place, other.place, SIMD2(repeating: share)), width: width + share * (abs(other.width) - width), values: simd_mix(values, other.values, SIMD4(repeating: share)))
    }
}
