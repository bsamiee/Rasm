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
}

extension VectorLine {
    public static func points(along segment: VectorSegment, from first: Float = 1, to last: Float = 1, tolerance: Float = 0.25) -> [Point] {
        func placed(_ point: SIMD2<Float>) -> CGPoint { CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)) }
        let path = CGMutablePath()
        path.move(to: placed(segment.endpoints.start))
        switch segment {
        case .line(_, let end): path.addLine(to: placed(end))
        case .quadratic(_, let control, let end): path.addQuadCurve(to: placed(end), control: placed(control))
        case .cubic(_, let one, let other, let end): path.addCurve(to: placed(end), control1: placed(one), control2: placed(other))
        }
        let pieces = VectorSegment.contours(of: path.flattened(threshold: CGFloat(tolerance))).joined().map(\.endpoints)
        let places: [SIMD2<Float>] = pieces.prefix(1).map(\.start) + pieces.map(\.end)
        let lengths = places.adjacentPairs().map { one, other in simd_distance(one, other) }.reductions(0, +)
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

    var stations: [(point: Point, distance: Float)] {
        let finite = points.filter { point in point.place.x.isFinite && point.place.y.isFinite && point.width.isFinite }
        let held = finite.chunked { one, other in one.place == other.place }.compactMap(\.last)
        let distances = held.adjacentPairs().map { one, other in simd_distance(one.place, other.place) }.reductions(0, +)
        let all = zip(held, distances).map { point, distance in (point: point, distance: distance) }
        let end = shown * (distances.last ?? 0)
        let beyond = all.partitioningIndex { station in station.distance >= end }
        let isInside = beyond > 0 && beyond < all.count
        switch (shown > 0, shown < 1 && isInside) {
        case (false, _): return []
        case (true, false): return all
        case (true, true):
            let (from, to) = (all[beyond - 1], all[beyond])
            let share = (end - from.distance) / (to.distance - from.distance)
            let width: Float = from.point.width + share * (to.point.width - from.point.width)
            let cut = Point(simd_mix(from.point.place, to.point.place, SIMD2(repeating: share)), width: width, values: simd_mix(from.point.values, to.point.values, SIMD4(repeating: share)))
            return all[..<beyond] + [(point: cut, distance: end)]
        }
    }

    private func joints(_ stations: [(point: Point, distance: Float)]) -> [vector_joint] {
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        let response = tint ?? FieldResponse()
        let knots = response.knots.sorted { a, b in a.at < b.at }.map { knot in field_knot(at: knot.at, value: knot.value) }
        let rows = unsafe field_knot_rows(first: arena.list(knots).map { first in unsafe UnsafePointer(first) }, count: UInt32(knots.count), offset: 0)
        let ramp = unsafe field_response(knots: rows, blend: response.blend, measure: response.measure)
        return stations.map { station in
            let point = station.point
            let color = unsafe field_response_at(ramp, point.values)
            return vector_joint(position: packed_float3(x: point.place.x, y: point.place.y, z: 0), width: point.width, values: color)
        }
    }

    private func pens(on path: Int) -> [Pen] {
        let line = Pen(path: path, stroke: VectorRibbons.Stroke(width: stroke.width, style: stroke.style, softness: softness, medium: medium), color: color, lean: lean)
        let running = pulses.flatMap { pulses -> Pen? in
            let spacing = max(pulses.spacing, 1)
            let length = min(max(pulses.length, 0), spacing)
            let passed = Float(pulses.passed.truncatingRemainder(dividingBy: Double(spacing)))
            let style = VectorStrokeStyle(start: .butt, end: .butt, dashes: [length, spacing - length], dashPhase: length / 2 - passed, dashFade: max(0, pulses.fade))
            return length > 0 ? Pen(path: path, stroke: VectorRibbons.Stroke(width: stroke.width, style: style), color: pulses.color, lean: .zero) : nil
        }
        return [line] + [running].compactMap(\.self)
    }

    public static func pass(
        _ lines: [Self], into target: any MTLTexture, page: vector_page = vector_page(), heights: (any MTLTexture)? = nil, load: MTLLoadAction = .load, graph: inout PassGraph
    ) throws(RenderingError) -> Pass {
        let drawn = lines.map { line in (line: line, stations: line.stations) }.filter { line in !line.stations.isEmpty }
        let firsts = drawn.map(\.stations.count).reductions(0, +)
        let paths = zip(drawn, firsts).map { line, first in vector_ribbon_path(first_joint: UInt32(first), joint_count: UInt32(line.stations.count), closed: 0) }
        let stations = drawn.flatMap(\.stations)
        let joints = drawn.flatMap { line in line.line.joints(line.stations) }
        let colored = drawn.contains { row in row.line.tint != nil || row.line.softness > 0 || row.stations.contains { entry in entry.point.values != .one } }
        let pens = drawn.enumerated().flatMap { path, line in line.line.pens(on: path) }
        let ribbons = pens.enumerated().map { index, pen in
            var ribbon = vector_ribbon()
            (ribbon.path, ribbon.stroke, ribbon.paint, ribbon.lean) = (UInt32(pen.path), UInt32(index), UInt32(index), pen.lean)
            ribbon.start.values = joints[firsts[pen.path]].values
            ribbon.end = vector_ribbon_end(piece: max(paths[pen.path].joint_count, 2) - 2, share: 1, values: joints[firsts[pen.path + 1] - 1].values)
            (ribbon.beneath, ribbon.beneath_paint) = (UInt32(vector_shape.absent_index), UInt32(vector_shape.absent_index))
            return ribbon
        }
        let extent = SIMD2(Float(target.width), Float(target.height))
        let (across, down) = (SIMD4<Float>(2 / extent.x, 0, 0, 0), SIMD4<Float>(0, -2 / extent.y, 0, 0))
        let view = vector_ribbon_view(transform: packed_float4x4(rows: (across, down, .zero, SIMD4(-1, 1, 0, 1))), extent: extent, scale: 1, nearest: 0x1p-20, moving: 0)
        let drawing = VectorRibbons(
            strokes: pens.map(\.stroke), paints: pens.map(\.color), joined: VectorRibbons.Joined(paths: .array(paths), joints: .array(joints), distances: .array(stations.map(\.distance))), view: view,
            page: page, heights: heights, gathers: !colored && pens.contains { pen in pen.color.w < 1 || pen.stroke.medium != nil }, colored: colored)
        let runs: [(ribbons: Pass.Argument, grid: Pass.MeshGrid)] = pens.isEmpty ? [] : [(ribbons: .array(ribbons), grid: .threadgroups(MTLSize(width: pens.count, height: 1, depth: 1)))]
        return try drawing.pass(runs, into: target, load: load, label: "Lines", graph: &graph)
    }
}
