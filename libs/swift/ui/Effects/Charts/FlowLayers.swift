public import ChartsLayout
internal import Foundation
internal import Imaging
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

@MemberwiseInit(.public) public struct ArrowLayer: ChartLayer {
    @Init(label: "_") public var field: FlowField
    public var spacing: Double = 24
    public var shape: chart_shape = chart_shape(corners: 3, inset: 0, roundness: 0, arm: 0, aspect: 2, turn: 0)
    public var lengths: ClosedRange<Float>
    public var radius: Float = 5
    public var colors: ColorScale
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension value_scale { fileprivate var strongest: Float { max(abs(lowest), abs(highest)) } }

extension FlowField {
    private func axes(on frame: ChartFrame, over area: CGRect) -> SIMD2<Double> {
        let right: Double = Double(area.width) / (frame.across.highest - frame.across.lowest)
        let down: Double = Double(area.height) / (frame.up.lowest - frame.up.highest)
        return SIMD2(right, second == .up ? down : -down) / max(abs(right), abs(down))
    }

    fileprivate func record(_ stated: chart_flow, on frame: ChartFrame, over area: CGRect, pixel: Double) throws(RenderingError) -> chart_flow {
        let extent = SIMD2(vectors.across.upperBound - vectors.across.lowerBound, vectors.up.upperBound - vectors.up.lowerBound)
        let isStraight = frame.layout == .rectangular && [frame.across, frame.up].allSatisfy { axis in axis.transfer == .linear }
        try RenderingError.require(vectors.columns == nil && isStraight && extent.min() > 0, .parameters)
        let (isFalling, rise): (Bool, Double) = (vectors.rows == .falling, frame.up.highest - frame.up.lowest)
        let texels: SIMD2<Double> = SIMD2(Double(vectors.texture.width), Double(vectors.texture.height)) / extent
        let above: Double = isFalling ? vectors.up.upperBound - frame.up.highest : frame.up.highest - vectors.up.lowerBound
        let start: SIMD2<Double> = SIMD2(frame.across.lowest - vectors.across.lowerBound, above) * texels
        let way: SIMD2<Double> = SIMD2(frame.across.highest - frame.across.lowest, isFalling ? rise : -rise) * texels
        let step: SIMD2<Double> = way * pixel / SIMD2(Double(area.width), Double(area.height))
        var record = stated
        (record.corner, record.step) = (SIMD2<Float>(start), SIMD2<Float>(step))
        (record.axes, record.direction) = (SIMD2<Float>(axes(on: frame, over: area)), direction)
        return record.held
    }

    fileprivate func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let ways = axes(on: pointer.frame, over: pointer.area)
        return try await vectors.texel(by: pointer).flatMap { cell, lattice, held in
            let vector = SIMD2(Double(held.x), Double(held.y))
            let length = (vector * vector).sum().squareRoot()
            var hit = lattice.hit(in: cell, rows: 1, value: length, on: pointer.frame)
            hit.turn = length > 0 ? .radians(atan2(vector.x * ways.x, -vector.y * ways.y)) : nil
            return length.isFinite ? hit : nil
        }
    }

    fileprivate func plan(
        _ flow: chart_flow, size: SIMD2<Int>, following factors: [(chart_flow_role, Pass.Plan.Resource)] = [], writing: [chart_flow_role: Pass.Plan.Resource],
        trails: chart_trails = unsafe chart_trails(), knots: [field_knot] = []
    ) -> Pass.Plan {
        let (width, height) = (UInt32(vectors.texture.width), UInt32(vectors.texture.height))
        nonisolated(unsafe) let trails = unsafe trails
        let given: [(chart_flow_role, Pass.Plan.Resource)] = factors + [(.vectors, .texture(vectors.texture))]
        let reading: [chart_flow_role: Pass.Plan.Resource?] = Dictionary(uniqueKeysWithValues: given.map { role, resource in (role, resource) })
        return Pass.Plan(size: size, reading: reading, writing: writing, library: .bundle(EffectLibrary.bundle)) { request, storage, bytes, refusal in
            knots.withUnsafeBufferPointer { knots in
                let drawing = unsafe chart_flow_drawing(flow: flow, width: width, height: height, trails: trails, knots: knots.baseAddress, knot_count: knots.count)
                return withUnsafePointer(to: drawing) { drawing in unsafe chart_flow_plan(drawing, request, storage, bytes, refusal) }
            }
        }
    }
}

extension StreakLayer {
    private func stated(pixel: Double) -> chart_flow {
        chart_flow().with { flow in
            (flow.length, flow.grain, flow.spacing, flow.steps) = (Float(length / pixel), Float(grain / pixel), 1, UInt32(clamping: steps))
            (flow.contrast, flow.ripple, flow.phase, flow.seed, flow.reference) = (contrast, ripple, phase, seed, colors.scale.strongest)
        }
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { stated(pixel: Double(frame.context.pixelLength)).refusals + colors.refusals }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] { page.isNumbered ? [] : try drawn(on: page, graph: &graph) }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? { try await field.hit(by: pointer) }

    private func drawn(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let flow = try field.record(stated(pixel: page.pixel), on: page.frame, over: page.area, pixel: page.pixel)
        let streaks = try graph.effectTexture(like: page.target, format: .rgba32Float, label: "Chart.Streaks")
        let picture = try graph.effectTexture(like: page.target, format: .rgba16Float, label: "Chart.Picture")
        let size = SIMD2(page.target.width, page.target.height)
        var laid = unsafe chart_scaled(colors.scale, columns: UInt32(size.x), rows: UInt32(size.y), width: Float(size.x), height: Float(size.y))
        unsafe (laid.tone, laid.encoding) = (.z, page.placement.encoding)
        let colored = try unsafe colors.pass(streaks, in: .x, covering: .y, lit: (streaks, SIMD2(tones.lowerBound, tones.upperBound)), into: picture, laid: laid, resolving: page.context)
        let traced = unsafe field.plan(flow, size: size, writing: [.streaks: .texture(streaks)])
        return [.plan(traced), colored] + (try ImagePresentation().passes(picture, into: page.target, load: .load))
    }
}

extension ArrowLayer {
    private var stated: chart_flow {
        chart_flow().with { flow in
            (flow.spacing, flow.grain, flow.steps, flow.reference) = (Float(spacing), 1, 1, value_scale(from: lengths.lowerBound, to: lengths.upperBound).strongest)
        }
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { stated.refusals + shape.refusals + colors.scale.refusals }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] { page.isNumbered ? [] : try drawn(on: page, graph: &graph) }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? { try await field.hit(by: pointer) }

    private func drawn(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let size = SIMD2(Int(page.area.width.rounded(.up)), Int(page.area.height.rounded(.up)))
        let flow = try field.record(stated, on: page.frame, over: page.area, pixel: 1)
        let places = flow.arrows(width: Float(size.x), height: Float(size.y))
        let count = Int(places.x) * Int(places.y)
        let arrows = try graph.buffer(of: chart_arrow.self, count: count, label: "Chart.Arrows")
        func column(_ path: PartialKeyPath<chart_arrow>, plus offset: Int = 0) throws(RenderingError) -> ChartColumn {
            try ChartColumn(arrows, of: .float32, count: count, offset: (MemoryLayout<chart_arrow>.offset(of: path) ?? 0) + offset, stride: MemoryLayout<chart_arrow>.stride)
        }
        let speed = try column(\.length)
        let marks = MarkLayer(
            MarkLayer.Rows(
                across: try column(\.at), up: try column(\.at, plus: MemoryLayout<Float>.stride), radius: .area(speed, over: lengths, radius: radius), turn: ChartChannel(try column(\.turn)),
                color: .colors(speed, on: colors)), shapes: [shape])
        let sheet = ChartFrame(across: ChartAxis(from: 0, to: Double(page.area.width)), up: ChartAxis(from: Double(page.area.height), to: 0))
        try unsafe graph.encode(field.plan(flow, size: size, writing: [.arrows: .buffer(arrows)]))
        return try marks.passes(on: page.holding(sheet), graph: &graph)
    }
}

extension TrailLayer {
    private var stated: (flow: chart_flow, trails: chart_trails) {
        let flow = chart_flow().with { flow in
            (flow.spacing, flow.grain, flow.steps, flow.seed, flow.reference) = (Float(spacing), 1, 1, seed, colors.scale.strongest)
        }
        var trails = unsafe chart_trails()
        unsafe (trails.life, trails.tail) = (SIMD2(Float(life.lowerBound), Float(life.upperBound)), Float(tail))
        unsafe (trails.pace, trails.time) = (Float(speed), Float(time.truncatingRemainder(dividingBy: 0x1p16)))
        unsafe (trails.density, trails.thickness, trails.strength, trails.fading) = (Float(density.value), Float(thickness.value), Float(strength.value), fading)
        unsafe (trails.stations, trails.scale) = (UInt32(clamping: stations), colors.scale)
        return unsafe (flow, trails)
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let stated = unsafe stated
        let fields = [density, thickness, strength].compactMap(\.follows).flatMap(\.field.refusals)
        let parts: [[RenderingError.Refusal]] = unsafe [stated.flow.refusals, stated.trails.refusals, fields, stroke.style.refusals, medium.refusals, paper.tooth.refusals]
        return Array(parts.joined())
    }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] { page.isNumbered ? [] : try drawn(on: page, graph: &graph) }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? { try await field.hit(by: pointer) }

    private func drawn(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let size = SIMD2(Int(page.area.width.rounded(.up)), Int(page.area.height.rounded(.up)))
        let across = abs(Double(page.area.width) / (page.frame.across.highest - page.frame.across.lowest))
        let up = abs(Double(page.area.height) / (page.frame.up.highest - page.frame.up.lowest))
        var stated = unsafe stated
        let flow = try unsafe field.record(stated.flow, on: page.frame, over: page.area, pixel: 1)
        let knots = colors.knots(in: page.context)
        unsafe (stated.trails.pace, stated.trails.encoding) = (Float(speed * max(across, up)), page.placement.encoding)
        unsafe stated.trails.colors = field_response(of: knots, blend: colors.blend)
        let trails = unsafe stated.trails.held
        let numbers: [(role: chart_flow_role, mask: Following?)] = [(.density, density.follows), (.thickness, thickness.follows), (.strength, strength.follows)]
        let textures = EffectTextures(destination: field.vectors.texture, session: page.session)
        let lying = EffectFrame(covering: field.vectors.texture).at(time)
        let followed = numbers.compactMap { role, mask in mask.map { mask in (role, mask) } }
        let factors = try followed.map { role, mask throws(RenderingError) in (role, Pass.Plan.Resource.texture(try graph.picture(of: mask, over: textures, in: lying))) }
        let places = flow.arrows(width: Float(size.x), height: Float(size.y))
        let count = Int(places.x) * Int(places.y)
        let points = unsafe count * Int(trails.stations)
        let joints = try graph.buffer(of: vector_joint.self, count: points, label: "Chart.TrailJoints")
        let distances = try graph.buffer(of: Float.self, count: points, label: "Chart.TrailDistances")
        let paths = try graph.buffer(of: vector_ribbon_path.self, count: count, label: "Chart.TrailPaths")
        let ribbons = try graph.buffer(of: vector_ribbon.self, count: count, label: "Chart.Trails")
        let paints = try graph.buffer(of: vector_paint.self, count: count, label: "Chart.TrailPaints")
        try unsafe graph.encode(
            field.plan(
                flow, size: size, following: factors, writing: [.joints: .buffer(joints), .distances: .buffer(distances), .paths: .buffer(paths), .trails: .buffer(ribbons), .paints: .buffer(paints)],
                trails: trails, knots: knots))
        let isOpen = fading > 0 || strength.value < 1 || strength.follows != nil
        let gathers = medium != nil || isOpen || knots.contains { knot in knot.value.w < 1 }
        let drawing = VectorRibbons(
            strokes: [VectorRibbons.Stroke(width: stroke.width, style: stroke.style, medium: medium)], painted: .buffer(paints),
            joined: VectorRibbons.Joined(paths: .buffer(paths), joints: .buffer(joints), distances: .buffer(distances)), view: page.placement.view(nearest: 0x1p-20), page: page.sheet(of: paper),
            heights: paper.heights, gathers: gathers)
        let grid = Pass.MeshGrid.threadgroups(MTLSize(width: count, height: 1, depth: 1))
        return [try drawing.pass([(ribbons: .buffer(ribbons), grid: grid)], into: page.target, label: "Chart.Trails", graph: &graph)]
    }
}
