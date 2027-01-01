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

extension VectorLine {
    public init(
        _ line: VectorPenLine, width: Float, color: SIMD4<Float>, style: VectorStrokeStyle = .standard, controls: [VectorStrokeStyle.Control] = [.width(by: .pressure)], medium: vector_medium? = nil,
        pressed: (SIMD2<Float>) -> Float = { _ in 1 }
    ) throws(RenderingError) {
        try RenderingError.require(line.samples.allSatisfy { sample in sample.place.isFinite }, .parameters)
        let leaned = line.samples.reduce(SIMD2<Float>.zero) { sum, sample in
            let across: Float = cos(sample.altitude)
            return sum + across * SIMD2<Float>(cos(sample.azimuth), sin(sample.azimuth))
        }
        try self.init(
            line.samples.map { sample in Point(sample.place, width: pressed(sample.place)) },
            stroke: VectorStroke(width: width, style: controls.isEmpty ? style : style.following(controls, along: line.samples)), color: color, medium: medium,
            lean: leaned / Float(max(line.samples.count, 1)))
    }

    var stations: [[(point: Point, distance: Float)]] {
        let runs = points.split { point in !point.isFinite }.flatMap { connected in
            connected.chunked { point, _ in point.width.sign != .minus }.map { run in run.chunked { first, second in first.place == second.place }.compactMap(\.last) }
        }
        let lengths = runs.map { run in run.adjacentPairs().map { one, other -> Double in simd_distance(SIMD2<Double>(one.place), SIMD2<Double>(other.place)) } }
        let starts = lengths.reductions(0.0) { (total: Double, run: [Double]) in total + run.reduce(0.0, +) }
        let total = starts.last ?? 0
        let end: Double = shown <= 0 ? 0 : shown < 1 && total > 0 ? Double(Float(total * Double(shown))) : .infinity
        return zip(runs, zip(starts, lengths)).map { run, measured -> [(point: Point, distance: Float)] in
            let placed = zip(run, measured.1.lazy.reductions(measured.0, +)).map { point, distance in (point: point, distance: distance) }
            let whole = placed.prefix { station in station.distance < end }
            let cut = zip(whole.suffix(1), placed.dropFirst(whole.count)).map { from, to in
                let share = (end - from.distance) / (to.distance - from.distance)
                return (point: end == to.distance ? to.point : from.point.mixed(with: to.point, by: share), distance: end)
            }
            return chain(whole, cut).map { station in (point: station.point, distance: Float(station.distance)) }
        }.filter { run in !run.isEmpty }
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
        let lengths = places.adjacentPairs().reductions(0.0) { total, pair in total + simd_distance(SIMD2<Double>(pair.0), SIMD2<Double>(pair.1)) }
        let whole = lengths.last ?? 0
        return zip(places, lengths).map { place, length in
            let share = whole > 0 ? length / whole : 0
            return Point(place, width: max(0, Float((1 - share) * Double(first) + share * Double(last))))
        }
    }

    public static func paths(along stations: [field_branch_station]) -> [[Point]] {
        func point(_ station: field_branch_station) -> Point { Point(SIMD2(station.position.x, station.position.y), width: 2 * station.radius) }
        return stations.indices.chunked { row, next in Int(stations[next].parent) == row + 1 }.map { path in
            let fork = Int(stations[path.lowerBound].parent)
            let parent: [field_branch_station] = fork > 0 && fork <= path.lowerBound ? [stations[fork - 1]] : []
            return (parent + stations[path]).map(point)
        }.filter { path in path.count > 1 }
    }

    public static func pass(
        _ lines: [Self], into target: any MTLTexture, page: vector_page = vector_page(), heights: (any MTLTexture)? = nil, load: MTLLoadAction = .load, graph: inout PassGraph
    ) throws(RenderingError) -> Pass {
        try RenderingError.require(graph.commandQueue.device === target.device, .sameDevice)
        try RenderingError.requireCompatible([heights].compactMap(\.self), target)
        try RenderingError.require(heights?.allows(.shaderRead) != false, .textureUsage(.shaderRead))
        let drawn = try lines.map { line throws(RenderingError) in
            _ = try UInt32(rows: line.tint?.knots.count ?? 0)
            let runs = line.stations
            try RenderingError.require(runs.last?.last?.distance.isFinite != false, .parameters)
            return (line: line, runs: runs)
        }.filter { line in !line.runs.isEmpty }
        switch drawn.first {
        case nil: return .render(into: target, load: load, label: "Lines")
        case .some: break
        }
        _ = try UInt32(rows: drawn.count)
        let joints = drawn.map { line, runs in line.joints(runs) }
        let firsts = joints.lazy.reductions(0) { total, row in total + row.count }
        let paths = try zip(joints, firsts).map { joints, first throws(RenderingError) in
            vector_ribbon_path(first_joint: try UInt32(rows: first, adding: joints.count), joint_count: UInt32(joints.count), closed: 0)
        }
        let pens = drawn.enumerated().flatMap { path, entry in
            entry.line.pens(on: path, isColored: entry.line.tint != nil || entry.line.softness > 0 || joints[path].contains { joint in joint.values != .one })
        }
        _ = try UInt32(rows: pens.count)
        let ribbons = pens.enumerated().flatMap { index, pen in
            let counts = drawn[pen.path].runs.lazy.map(\.count)
            return zip(counts, counts.reductions(0, +)).map { count, first -> vector_ribbon in
                let (values, last, absent) = (joints[pen.path], first + count - 1, UInt32(vector_shape.absent_index))
                let start = vector_ribbon_end(piece: UInt32(first), share: 0, values: values[first].values)
                let end = vector_ribbon_end(piece: UInt32(max(last - 1, first)), share: count > 1 ? 1 : 0, values: values[last].values)
                return vector_ribbon(path: UInt32(pen.path), start: start, end: end, stroke: UInt32(index), beneath: absent, paint: UInt32(index), beneath_paint: absent, identity: 0, lean: pen.lean)
            }
        }
        let distances = drawn.flatMap { line in line.runs.joined().map(\.distance) }
        let joined = VectorRibbons.Joined(paths: .array(paths), joints: .array(joints.flatMap(\.self)), distances: .array(distances))
        let base = VectorRibbons(strokes: pens.map(\.stroke), paints: pens.map(\.color), joined: joined, view: vector_ribbon_view(over: SIMD2<Float>(target.extent)), page: page, heights: heights)
        _ = try UInt32(rows: ribbons.count)
        let groups = ribbons.indices.chunked { one, other in
            let (one, other) = (pens[Int(ribbons[one].stroke)], pens[Int(ribbons[other].stroke)])
            return (one.isColored, one.gathers) == (other.isColored, other.gathers)
        }
        return .recorded("Lines", filling: target) { graph throws(RenderingError) in
            var drawing = base
            let (columns, table) = try (drawing.columns(in: &graph), Pass.Argument.array(ribbons).uploaded(in: &graph))
            let passes = try groups.enumerated().map { number, rows throws(RenderingError) in
                let pen = pens[Int(ribbons[rows.lowerBound].stroke)]
                (drawing.colored, drawing.gathers) = (pen.isColored, pen.gathers)
                let slice = VectorRibbons.Slice(ribbons: table, grid: .threadgroups(MTLSize(width: rows.upperBound, height: 1, depth: 1))) { row in
                    (pieces: Int(ribbons[row].end.piece - ribbons[row].start.piece) + 1, stroke: Int(ribbons[row].stroke), beneath: nil)
                }
                return try drawing.passes([slice], from: rows.lowerBound, sharing: columns, into: target, load: number == 0 ? load : .load, label: "Lines", graph: &graph)
            }.flatMap(\.self)
            try graph.encode(passes)
        }
    }

    private func joints(_ runs: [[(point: Point, distance: Float)]]) -> [vector_joint] {
        RecordArena.with { arena in
            let ramp = unsafe tint.map { response in unsafe response.record(in: arena) }
            return runs.enumerated().flatMap { index, run in
                run.enumerated().map { offset, station in
                    let point = station.point
                    let color = unsafe ramp.map { ramp in unsafe field_response_at(ramp, point.values) } ?? point.values
                    let lifted = offset == run.count - 1 && index < runs.count - 1
                    return vector_joint(position: packed_float3(x: point.place.x, y: point.place.y, z: 0), width: lifted ? -abs(point.width) : point.width, values: color)
                }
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
}

extension VectorLine.Point {
    fileprivate var isFinite: Bool { place.isFinite && width.isFinite && values.isFinite }

    fileprivate func mixed(with other: Self, by share: Double) -> Self {
        let point = simd_mix(SIMD2<Double>(place), SIMD2<Double>(other.place), SIMD2(repeating: share))
        let ink = simd_mix(SIMD4<Double>(values), SIMD4<Double>(other.values), SIMD4(repeating: share))
        return Self(SIMD2(point), width: Float(Double(abs(width)) * (1 - share) + Double(abs(other.width)) * share), values: SIMD4(ink))
    }
}

private struct Pen {
    let path: Int
    let stroke: VectorRibbons.Stroke
    let color: SIMD4<Float>
    let lean: SIMD2<Float>
    let isColored: Bool

    var gathers: Bool { !isColored && (color.w < 1 || stroke.medium != nil) }
}
