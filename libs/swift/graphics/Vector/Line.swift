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

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.place == rhs.place && lhs.width == rhs.width && lhs.width.sign == rhs.width.sign && lhs.values == rhs.values }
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
    public var identity: UInt32 = 0
}

extension VectorLine {
    public init(
        _ line: VectorPenLine, width: Float, color: SIMD4<Float>, style: VectorStrokeStyle = .standard, controls: [VectorStrokeStyle.Control] = [.width(by: .pressure)], medium: vector_medium? = nil,
        pressed: (SIMD2<Float>) throws(RenderingError) -> Float = { _ in 1 }
    ) throws(RenderingError) {
        try RenderingError.require(line.samples.allSatisfy { sample in sample.place.isFinite }, .parameters)
        let points = try line.samples.map { sample throws(RenderingError) in Point(sample.place, width: try pressed(sample.place)) }
        let leaned = line.samples.reduce(SIMD2<Float>.zero) { sum, sample in
            let across: Float = cos(sample.altitude)
            return sum + across * SIMD2<Float>(cos(sample.azimuth), sin(sample.azimuth))
        }
        try self.init(
            points, stroke: VectorStroke(width: width, style: controls.isEmpty ? style : style.following(controls, along: line.samples)), color: color, medium: medium,
            lean: leaned / Float(max(line.samples.count, 1)))
    }

    public var stations: [[(point: Point, distance: Float)]] {
        let samples = shown <= 0 ? [] : points
        let distances: [Double] = samples.adjacentPairs().reductions(0.0) { distance, pair in
            let (from, to) = pair
            return from.connects(to: to) ? distance + simd_distance(SIMD2<Double>(from.place), SIMD2<Double>(to.place)) : distance
        }
        let total = distances.last ?? 0
        let stop = shown < 1 && total > 0 ? distances.partitioningIndex { Float($0 / total) >= shown } : samples.endIndex
        let end = total * Double(shown)
        func measured(_ joint: ArraySlice<Point>) -> (point: Point, distance: Float) {
            let index = joint.startIndex
            let distance = distances[index]
            let to = samples[joint.endIndex - 1]
            let clipped = index == stop && Float(distance / total) > shown
            let point = clipped ? samples[index - 1].mixed(with: to, by: (end - distances[index - 1]) / (distance - distances[index - 1])) : to
            return (point, Float(clipped ? end : distance))
        }
        let runs = samples.lazy.chunked { point, next in point.connects(to: next) }
        let visible = runs.prefix { $0.startIndex < stop }.filter { $0.first?.isFinite == true }
        return visible.map { run -> [(point: Point, distance: Float)] in
            let joints = run.lazy.chunked { first, second in first.place == second.place }
            return joints.prefix { $0.startIndex <= stop }.map(measured)
        }
    }

    public static func points(along segment: VectorSegment, from first: Float = 1, to last: Float = 1, tolerance: Float = 0.25) -> [Point] {
        switch segment {
        case _ where !segment.isFinite || !tolerance.isFinite || tolerance <= 0: return []
        case .line(let start, let end): return [Point(start, width: max(0, first)), Point(end, width: max(0, last))]
        case .quadratic, .cubic: break
        }
        let curve = VectorPath([segment], closed: false).cgPath()
        let places = curve.map { VectorPath($0.flattened(threshold: CGFloat(tolerance))).points } ?? []
        let lengths = places.adjacentPairs().reductions(0.0) { total, pair in total + simd_distance(SIMD2<Double>(pair.0), SIMD2<Double>(pair.1)) }
        let whole = lengths.last ?? 0
        return zip(places, lengths).map { place, length in
            let share = whole > 0 ? length / whole : 0
            let width =
                switch share {
                case 0: first
                case 1: last
                default: Float((1 - share) * Double(first) + share * Double(last))
                }
            return Point(place, width: max(0, width))
        }
    }

    public static func paths(along stations: [field_branch_station]) -> [[Point]] {
        func point(_ station: field_branch_station) -> Point { Point(SIMD2(station.position.x, station.position.y), width: 2 * station.radius) }
        return stations.indices.lazy.chunked { row, next in Int(stations[next].parent) == row + 1 }.compactMap { path -> [Point]? in
            let fork = Int(stations[path.lowerBound].parent)
            let parent = fork > 0 && fork <= path.lowerBound ? stations[(fork - 1)..<fork] : stations.prefix(0)
            let branch = chain(parent, stations[path])
            return branch.count > 1 ? branch.map(point) : nil
        }
    }

    public static func pass(
        _ lines: [Self], into target: any MTLTexture, page: vector_page = vector_page(), heights: (any MTLTexture)? = nil, load: MTLLoadAction = .load, output: VectorRibbons.Output = .color,
        identities: (texture: any MTLTexture, load: MTLLoadAction)? = nil, graph: inout PassGraph
    ) throws(RenderingError) -> Pass {
        let visible = lines.compactMap { line -> MeasuredLine? in
            let runs = line.stations
            return runs.isEmpty ? nil : MeasuredLine(line: line, runs: runs)
        }
        let paper = visible.contains { $0.line.medium != nil } ? heights : nil
        try output.require(target, heights: paper, identities: identities?.texture, on: graph.commandQueue.device)
        _ = try UInt32(rows: visible.count)
        let starts: [Int] = visible.reductions(0) { first, entry in first + entry.count }
        let paths = try visible.indices.map { path throws(RenderingError) -> vector_ribbon_path in
            let entry = visible[path]
            _ = try UInt32(rows: entry.line.tint?.knots.count ?? 0)
            try RenderingError.require(entry.runs.last?.last?.distance.isFinite != false, .parameters)
            let first = starts[path]
            let count = starts[path + 1] - first
            return vector_ribbon_path(first_joint: try UInt32(rows: first, adding: count), joint_count: UInt32(count), closed: 0)
        }
        let joints: [vector_joint] = RecordArena.with { arena in
            visible.flatMap { entry in
                let runs = entry.runs
                let ramp = unsafe entry.line.tint.map { response in unsafe response.record(in: arena) }
                return runs.indices.lazy.flatMap { index in
                    let run = runs[index]
                    return run.indices.lazy.map { offset -> vector_joint in
                        let point = run[offset].point
                        let color = unsafe ramp.map { ramp in unsafe field_response_at(ramp, point.values) } ?? point.values
                        let lifted = offset == run.count - 1 && index < runs.count - 1
                        let position = packed_float3(x: point.place.x, y: point.place.y, z: 0)
                        return vector_joint(position: position, width: lifted ? -abs(point.width) : point.width, values: color)
                    }
                }
            }
        }
        let pens: [Pen] = visible.indices.flatMap { path in visible[path].pens(on: path) }
        _ = try UInt32(rows: pens.count)
        let ribbons: [vector_ribbon] = pens.indices.flatMap { index in
            let pen = pens[index]
            let entry = visible[pen.path]
            let counts = entry.runs.lazy.map { run in run.count }
            let offsets = counts.reductions(0) { first, count in first + count }
            let offset = starts[pen.path]
            let absent = UInt32(vector_shape.absent_index)
            return zip(counts, offsets).lazy.map { count, first -> vector_ribbon in
                let last = first + count - 1
                let start = vector_ribbon_end(piece: UInt32(first), share: 0, values: joints[offset + first].values)
                let end = vector_ribbon_end(piece: UInt32(max(last - 1, first)), share: count > 1 ? 1 : 0, values: joints[offset + last].values)
                return vector_ribbon(
                    path: UInt32(pen.path), start: start, end: end, stroke: UInt32(index), beneath: absent, paint: UInt32(index), beneath_paint: absent, identity: entry.line.identity, lean: pen.lean)
            }
        }
        let distances: [Float] = visible.lazy.flatMap { $0.runs.joined() }.map { $0.distance }
        _ = try UInt32(rows: ribbons.count)
        let strokes = pens.map(\.stroke)
        let paints = pens.map(\.color)
        let colored = pens.contains(where: \.isColored)
        func mode(_ row: Int) -> (colored: Bool, gathers: Bool, inked: Bool) {
            let pen = pens[Int(ribbons[row].stroke)]
            return (pen.isColored, output == .color && pen.gathers, pen.stroke.medium != nil)
        }
        let sections = ribbons.indices.chunked { previous, next in mode(previous) == mode(next) }
        let groups = sections.map { rows in (rows, mode(rows.lowerBound)) }
        return groups.isEmpty
            ? VectorRibbons.render(into: target, load: load, identities: identities, label: "Lines")
            : .recorded("Lines", filling: target) { graph throws(RenderingError) in
                let joined = try VectorRibbons.Joined(paths: .uploading(paths.span, in: &graph), joints: .uploading(joints.span, in: &graph), distances: .uploading(distances.span, in: &graph))
                let base = VectorRibbons(
                    strokes: strokes, paints: paints, joined: joined, view: vector_ribbon_view(over: SIMD2<Float>(target.extent)), page: page, heights: paper, hasHalos: false, colored: colored,
                    output: output, identities: identities)
                let columns = try base.columns(in: &graph)
                let passes = try groups.map { rows, mode throws(RenderingError) -> [Pass] in
                    var drawing = base
                    (drawing.colored, drawing.gathers) = (mode.colored, mode.gathers)
                    drawing.identities = identities.map { ($0.texture, rows.lowerBound == 0 ? $0.load : .load) }
                    let table = try Pass.Argument.uploading(ribbons.span.extracting(rows), in: &graph)
                    let slice = VectorRibbons.Slice(ribbons: table, grid: .threadgroups(MTLSize(width: rows.count, height: 1, depth: 1))) { row in
                        let ribbon = ribbons[rows.lowerBound + row]
                        return (pieces: Int(ribbon.end.piece - ribbon.start.piece) + 1, stroke: Int(ribbon.stroke), beneath: nil)
                    }
                    return try drawing.passes([slice], sharing: columns, inked: mode.inked, into: target, load: rows.lowerBound == 0 ? load : .load, label: "Lines", graph: &graph)
                }.flatMap(\.self)
                try graph.encode(passes)
            }
    }
}

private struct MeasuredLine {
    let line: VectorLine
    let runs: [[(point: VectorLine.Point, distance: Float)]]

    var count: Int { runs.reduce(0) { total, run in total + run.count } }

    func pens(on path: Int) -> [Pen] {
        let stroke = line.stroke
        let body = VectorRibbons.Stroke(width: stroke.width, style: stroke.style, softness: line.softness, medium: line.medium)
        let colored = line.tint != nil || line.softness > 0 || runs.joined().contains { station in station.point.values != SIMD4<Float>.one }
        let pen = Pen(path: path, stroke: body, color: line.color, lean: line.lean, isColored: colored)
        let running = line.pulses.flatMap { pulses -> Pen? in
            let spacing = max(pulses.spacing, 1)
            let length = min(max(pulses.length, 0), spacing)
            var style = stroke.style
            (style.start, style.end, style.fitsDashes) = (.butt, .butt, false)
            (style.dashes, style.dashFade) = ([length, spacing - length], max(0, pulses.fade))
            style.dashPhase = length / 2 - Float(pulses.passed.truncatingRemainder(dividingBy: Double(spacing)))
            return length > 0 ? Pen(path: path, stroke: VectorRibbons.Stroke(width: stroke.width, style: style), color: pulses.color, lean: .zero, isColored: false) : nil
        }
        return running.map { [pen, $0] } ?? [pen]
    }
}

extension VectorLine.Point {
    fileprivate var isFinite: Bool { place.isFinite && width.isFinite && values.isFinite }

    fileprivate func connects(to next: Self) -> Bool { width.sign == .plus && isFinite && next.isFinite }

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
