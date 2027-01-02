public import ChartsLayout
internal import Containers
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI
public import Vector
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FlowField: Equatable, Sendable {
    public enum Upright: Equatable, Sendable {
        case up
        case down
    }

    @Init(label: "_") public var vectors: ChartPicture
    public var second: Upright = .up
    public var direction: chart_direction = .vector
}

extension FlowField {
    fileprivate func record(_ stated: chart_flow, on frame: ChartFrame, over size: CGSize) throws(RenderingError) -> chart_flow {
        let extent = SIMD2(vectors.across.upperBound - vectors.across.lowerBound, vectors.up.upperBound - vectors.up.lowerBound)
        let isStraight =
            frame.layout == .rectangular
            && [frame.across.scale, frame.up.scale].allSatisfy { scale in scale.transfer == .linear && scale.period == 0 && shading_value_scale_axis(scale).z == 0.5 && scale.lowest != scale.highest }
        try RenderingError.require(vectors.columns == nil && isStraight && extent.min() > 0, .parameters)
        let (isFalling, rise): (Bool, Double) = (vectors.rows == .falling, frame.up.highest - frame.up.lowest)
        let texels: SIMD2<Double> = SIMD2(Double(vectors.texture.width), Double(vectors.texture.height)) / extent
        let above: Double = isFalling ? vectors.up.upperBound - frame.up.highest : frame.up.highest - vectors.up.lowerBound
        let start: SIMD2<Double> = SIMD2(frame.across.lowest - vectors.across.lowerBound, above) * texels
        let way: SIMD2<Double> = SIMD2(frame.across.highest - frame.across.lowest, isFalling ? rise : -rise) * texels
        var record = stated
        (record.corner, record.step) = (SIMD2<Float>(start), SIMD2<Float>(way / SIMD2(Double(size.width), Double(size.height))))
        (record.axes, record.direction) = (SIMD2<Float>(axes(on: frame, over: size)), direction)
        try RenderingError.require([record.step.x, record.step.y, record.axes.x, record.axes.y].allSatisfy(\.isNormal), .parameters)
        return record.held
    }

    fileprivate func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let projection = try record(chart_flow(), on: pointer.frame, over: pointer.area.size)
        let ways = SIMD2<Double>(projection.axes)
        return try await vectors.texel(by: pointer).flatMap { cell, lattice, held in
            let vector = SIMD2(Double(held.x), Double(held.y))
            let length = (vector * vector).sum().squareRoot()
            let (angle, period) = (atan2(vector.x * ways.x, -vector.y * ways.y), direction == .axis ? Double.pi : 2 * Double.pi)
            var hit = lattice.hit(in: cell, rows: 1, value: length, on: pointer.frame)
            hit.turn = length > 0 ? .radians(angle < 0 ? angle + period : angle.truncatingRemainder(dividingBy: period)) : nil
            return length.isFinite ? hit : nil
        }
    }

    fileprivate func traced(
        _ results: [chart_flow_role: Pass.Plan.Resource], by drawing: chart_flow_drawing, reading given: [chart_flow_role: Pass.Plan.Resource?] = [:], over size: SIMD2<Int>
    ) -> Pass.Plan {
        Pass.Plan(
            unsafe chart_flow_plan, drawing, size: size, reading: given.merging([.vectors: .texture(vectors.texture)]) { given, _ in given }, writing: results, library: EffectLibrary.planLibrary)
    }

    fileprivate func drawing(_ flow: chart_flow, trails: chart_trails = chart_trails()) -> chart_flow_drawing {
        chart_flow_drawing(flow: flow, width: UInt32(vectors.texture.width), height: UInt32(vectors.texture.height), trails: trails)
    }

    fileprivate func buffers<Output>(
        by drawing: chart_flow_drawing, reading given: [chart_flow_role: Pass.Plan.Resource?] = [:], over size: SIMD2<Int>, graph: inout PassGraph,
        _ assemble: ((chart_flow_role) throws(RenderingError) -> any MTLBuffer) throws(RenderingError) -> Output
    ) throws(RenderingError) -> Output {
        try RenderingError.require(drawing.places(over: size) > 0, .parameters)
        let (made, writing) = try graph.chartBuffers(label: "Chart.Flow", size: { drawing.size(width: Float(size.x), height: Float(size.y), of: $0) }, assemble)
        try graph.encode(traced(writing, by: drawing, reading: given, over: size))
        return made
    }

    private func axes(on frame: ChartFrame, over size: CGSize) -> SIMD2<Double> {
        let right = Double(size.width) / (frame.across.highest - frame.across.lowest)
        let down = Double(size.height) / (frame.up.lowest - frame.up.highest)
        return SIMD2(right, second == .up ? down : -down) / max(abs(right), abs(down))
    }
}

@MemberwiseInit(.public) public struct StreakLayer: ChartLayer {
    @Init(label: "_") public var field: FlowField
    public var colors: ColorScale
    public var length: Double = 24
    public var grain: Double = 2
    public var steps: Int = 16
    public var contrast: Float = 1
    public var tones: ClosedRange<Float> = 0.5...1.5
    public var ripple: Float = 0.3
    public var phase: Float = 0
    public var seed: UInt32 = 0
}

extension StreakLayer {
    public var authoredColors: [EffectColor] { colors.authoredColors }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { stated(pixel: Double(frame.pixelSize.width)).refusals + colors.refusals }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? { try await field.hit(by: pointer) }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let flow = try field.record(stated(pixel: Double(page.pixelSize.width)), on: page.frame, over: CGSize(width: page.target.width, height: page.target.height))
        let streaks = try graph.effectTexture(like: page.target, format: .rgba32Float, label: "Chart.Streaks")
        let traced = field.traced([.streaks: .texture(streaks)], by: field.drawing(flow), over: SIMD2(streaks.width, streaks.height))
        return [.plan(traced)] + (try page.scaled(streaks, colors: colors, lit: (streaks, SIMD2(tones.lowerBound, tones.upperBound)), graph: &graph))
    }

    private func stated(pixel: Double) -> chart_flow {
        chart_flow().with { flow in
            (flow.length, flow.grain, flow.spacing, flow.steps) = (Float(length / pixel), Float(grain / pixel), 1, UInt32(clamping: steps))
            (flow.contrast, flow.ripple, flow.phase, flow.seed, flow.reference) = (contrast, ripple, phase, seed, colors.scale.strongest)
        }
    }
}

@MemberwiseInit(.public) public struct ArrowLayer: ChartLayer {
    @Init(label: "_") public var field: FlowField
    public var spacing: Double = 24
    public var shape: chart_shape = chart_shape(corners: 3, inset: 0, roundness: 0, arm: 0, aspect: 2, turn: 0, tile: .zero, ink: 0)
    public var atlas: MarkAtlas? = nil
    public var lengths: ClosedRange<Float>
    public var radius: Float = 5
    public var colors: ColorScale
}

extension ArrowLayer {
    public var authoredColors: [EffectColor] { colors.authoredColors }

    private var stated: chart_flow {
        chart_flow().with { flow in (flow.spacing, flow.grain, flow.steps, flow.reference) = (Float(spacing), 1, 1, shading_value_scale(from: lengths.lowerBound, to: lengths.upperBound).strongest) }
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { stated.refusals + shape.refusals + colors.refusals }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? { try await field.hit(by: pointer) }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let size = page.points
        let flow = try field.record(stated, on: page.frame, over: CGSize(width: size.x, height: size.y))
        let drawing = field.drawing(flow)
        let arrows = try field.buffers(by: drawing, over: size, graph: &graph) { make throws(RenderingError) in try make(.arrows) }
        func column(_ member: PartialKeyPath<chart_arrow>, lane: Int = 0) throws(RenderingError) -> ChartColumn {
            try ChartColumn(arrows, member: member, lane: lane, count: drawing.places(over: size))
        }
        let speed = try column(\.length)
        let rows = ChartRows(
            across: try column(\.at), up: try column(\.at, lane: 1), radius: .area(speed, over: lengths, radius: radius), turn: ChartChannel(try column(\.turn)), color: ChartChannel(speed, on: colors)
        )
        let sheet = ChartFrame(across: ChartAxis(from: 0, to: Double(size.x)), up: ChartAxis(from: Double(size.y), to: 0))
        return try MarkLayer(rows, shapes: [shape], atlas: atlas).passes(on: page.holding(sheet), graph: &graph)
    }
}

@MemberwiseInit(.public) public struct TrailLayer: ChartLayer {
    @Init(label: "_") public var field: FlowField
    public var time: Double
    public var speed: Double = 1
    public var spacing: Double = 24
    public var life: ClosedRange<Double> = 2...4
    public var tail: Double = 1
    public var stations: Int = 24
    public var density: Varying = 1
    public var thickness: Varying = 1
    public var strength: Varying = 1
    public var fading: Float = 0
    public var stroke: VectorStroke = VectorStroke(width: 1.5)
    public var medium: vector_medium? = nil
    public var paper: SeriesLayer.Paper = SeriesLayer.Paper()
    public var colors: ColorScale
    public var seed: UInt32 = 0
}

extension TrailLayer {
    public var authoredColors: [EffectColor] { colors.authoredColors + [density, thickness, strength].flatMap(\.authoredColors) }

    private var stated: (flow: chart_flow, trails: chart_trails, refusals: [RenderingError.Refusal]) {
        let refusals = chart_trails.refusals(of: Double(stations), at: \.stations)
        let flow = chart_flow().with { flow in (flow.spacing, flow.grain, flow.steps, flow.seed, flow.reference) = (Float(spacing), 1, 1, seed, colors.scale.strongest) }
        let trails = chart_trails().with { trails in
            (trails.life, trails.tail, trails.stations) = (SIMD2(Float(life.lowerBound), Float(life.upperBound)), Float(tail), refusals.isEmpty ? UInt32(stations) : 0)
            (trails.pace, trails.time, trails.color.scale) = (Float(speed), Float(time), colors.scale)
            (trails.density, trails.thickness, trails.strength, trails.fading) = (Float(density.value), Float(thickness.value), Float(strength.value), fading)
        }
        return (flow, trails, refusals)
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let (stated, fields) = (stated, [density, thickness, strength].compactMap(\.follows).flatMap(\.field.refusals))
        let parts: [[RenderingError.Refusal]] = [stated.flow.refusals, stated.trails.refusals, stated.refusals, fields, colors.refusals, stroke.style.refusals, medium.refusals, paper.tooth.refusals]
        return Array(parts.joined())
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? { try await field.hit(by: pointer) }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let (size, stated, frame) = (page.points, stated, page.frame)
        try RenderingError.require(none: stated.refusals)
        let ways = SIMD2(Double(size.x) / (frame.across.highest - frame.across.lowest), Double(size.y) / (frame.up.highest - frame.up.lowest))
        let flow = try field.record(stated.flow, on: frame, over: CGSize(width: size.x, height: size.y))
        let table = try frame.table(beside: [ChartChannel(.number(0), on: colors)], in: page.context)
        let trails = stated.trails.with { trails in (trails.pace, trails.encoding, trails.color) = (Float(speed * max(abs(ways.x), abs(ways.y))), page.placement.encoding, table.channels[0]) }.held
        let lying = EffectFrame(covering: field.vectors.texture, context: page.context).at(time)
        let masks: [chart_flow_role: Following?] = [.density: density.follows, .thickness: thickness.follows, .strength: strength.follows]
        let followed = try masks.compactMapValues(\.self).mapKeyedValues { role, mask throws(RenderingError) -> Pass.Plan.Resource? in
            .texture(try graph.picture(of: mask, over: EffectTextures(destination: field.vectors.texture, session: page.session.instance(Int(role.rawValue))), in: lying))
        }
        let drawn = field.drawing(flow, trails: trails)
        let inputs = followed.merging([.knots: table.knots]) { mask, _ in mask }
        let made = try field.buffers(by: drawn, reading: inputs, over: size, graph: &graph) { make throws(RenderingError) in
            let joined = try VectorRibbons.Joined(paths: .buffer(make(.paths)), joints: .buffer(make(.joints)), distances: .buffer(make(.distances)))
            return (joined: joined, trails: try make(.trails), paints: try make(.paints))
        }
        let isOpen = fading > 0 || strength.value < 1 || strength.follows != nil || colors.knots(in: page.context).contains { knot in knot.value.w < 1 }
        let drawing = VectorRibbons(
            strokes: [VectorRibbons.Stroke(width: stroke.width, style: stroke.style, medium: medium)], painted: .buffer(made.paints), joined: made.joined, view: page.placement.view(nearest: 0x1p-20),
            page: page.sheet(of: paper), heights: paper.heights, gathers: medium != nil || isOpen, hasHalos: false)
        let grid = Pass.MeshGrid.threadgroups(MTLSize(width: drawn.places(over: size), height: 1, depth: 1))
        return [try drawing.pass([VectorRibbons.Slice(ribbons: .buffer(made.trails), grid: grid)], into: page.target, label: "Chart.Trails", graph: &graph)]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension chart_flow_drawing { fileprivate func places(over size: SIMD2<Int>) -> Int { self.size(width: Float(size.x), height: Float(size.y), of: .arrows) / MemoryLayout<chart_arrow>.stride } }
extension shading_value_scale { fileprivate var strongest: Float { max(abs(lowest), abs(highest)) } }
