internal import ChartsLayout
internal import Color
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Vector
internal import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SeriesLayer: ChartLayer {
    @MemberwiseInit(.public) public struct Halo: Equatable, Sendable {
        public var width: Float
        public var color: SIMD4<Float>
    }

    @MemberwiseInit(.public) public struct Line: Equatable, Sendable {
        @Init(label: "_") public var up: ChartColumn
        public var across: ChartColumn = .rows
        public var width: Float = 2
        public var style: VectorStrokeStyle = .standard
        public var color: SIMD4<Float> = SIMD4(0, 0, 0, 1)
        public var halo: Halo? = nil
    }

    @MemberwiseInit(.public) public struct Band: Equatable, Sendable {
        public var upper: Int
        public var lower: Int? = nil
        public var level: Double = 0
        public var colors: ColorScale
    }

    @Init(label: "_") public var lines: [Line]
    public var bands: [Band] = []
}

@MemberwiseInit(.public) public struct WaveformLayer: ChartLayer {
    @Init(label: "_") public var samples: ChartColumn
    public var bar: Double = 3
    public var gap: Double = 1
    public var playhead: Float = 0
    public var played: SIMD4<Float>
    public var remaining: SIMD4<Float>
    public var contrast: Float = 0.35
}

private struct ReducedSeries {
    let buckets: any MTLBuffer
    let plan: chart_buckets
    let pass: Pass
}

// --- [REDUCTION] -----------------------------------------------------------------------

extension ChartPage {
    fileprivate func reduced(_ series: [(across: ChartColumn, up: ChartColumn)], by size: Double, graph: inout PassGraph) throws(RenderingError) -> ReducedSeries {
        let (plan, most) = (chart_buckets(over: geometry, page: Float(size)), Int(chart_most_buckets))
        try RenderingError.require(1...most ~= Int(plan.count), .capacity(Int(plan.count), limit: most))
        let buckets = try graph.buffer(of: chart_bucket.self, count: Int(plan.count) * series.count, label: "Chart.Buckets")
        let rows = series.map { series in
            let count = [series.across.count, series.up.count].compactMap(\.self).min() ?? 0
            return chart_series(across: series.across.measured(from: frame.across.origin), up: series.up.measured(from: frame.up.origin), rows: UInt32(count), reserved: 0)
        }
        let read = series.flatMap { series in series.across.buffers + series.up.buffers }.map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)) }
        let pass = EffectLibrary.pass(
            "chart_series_buckets", buffers: [.buffer(buckets), .array(rows, accesses: read), .value(plan)],
            grid: .cooperative(MTLSize(width: Int(plan.count), height: series.count, depth: 1), simdgroups: 1))
        return ReducedSeries(buckets: buckets, plan: plan, pass: pass)
    }

    fileprivate func encoded(_ color: SIMD4<Float>) -> SIMD4<Float> {
        let linear = Gamut.sRGB.convert(SIMD3(Double(color.x), Double(color.y), Double(color.z)), to: space.gamut)
        return SIMD4(SIMD3<Float>(space == space.linear ? linear : space.gamut.encode(linear)), color.w)
    }
}

// --- [LINES] ---------------------------------------------------------------------------

extension SeriesLayer.Line {
    fileprivate func stroke(_ width: Float, firstDash: Int) -> vector_stroke {
        var stroke = vector_stroke()
        (stroke.width, stroke.offset, stroke.miter_limit, stroke.space) = (width, style.offset, style.miterLimit, style.space)
        (stroke.start_taper, stroke.end_taper, stroke.bristle_width, stroke.bristle_length) = (style.startTaper, style.endTaper, style.bristleWidth, style.bristleLength)
        (stroke.dash_phase, stroke.first_dash, stroke.dash_count) = (style.dashPhase, UInt32(firstDash), UInt32(style.dashes.count))
        (stroke.start_cap, stroke.end_cap, stroke.join) = (style.startCap, style.endCap, style.join)
        return stroke
    }
}

extension SeriesLayer {
    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] { lines.isEmpty ? [] : try drawn(on: page, graph: &graph) }

    private func drawn(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        try RenderingError.require(bands.allSatisfy { band in lines.indices.contains(band.upper) && band.lower.map(lines.indices.contains) ?? true }, .parameters)
        let reduced = try page.reduced(lines.map { line in (line.across, line.up) }, by: Double(page.area.width) / Double(page.target.width), graph: &graph)
        let (joints, runs) = (Int(reduced.plan.count) * Int(chart_joints_per_bucket), Int(reduced.plan.runs))
        let corners = try graph.buffer(of: vector_joint.self, count: joints * lines.count, label: "Chart.Joints")
        let distances = try graph.buffer(of: Float.self, count: joints * lines.count, label: "Chart.Distances")
        let counts = try graph.buffer(of: SIMD3<UInt32>.self, count: lines.count, label: "Chart.RunCounts")
        let ribbons = try graph.buffer(of: vector_ribbon.self, count: runs * lines.count, label: "Chart.Runs")
        let stated = lines.enumerated().map { index, line in
            var ribbon = vector_ribbon()
            (ribbon.path, ribbon.stroke, ribbon.paint, ribbon.identity) = (UInt32(index), UInt32(index), UInt32(index), UInt32(index + 1))
            let beneath = line.halo == nil ? UInt32(vector_none) : UInt32(lines.count + index)
            (ribbon.beneath, ribbon.beneath_paint) = (beneath, beneath)
            return ribbon
        }
        let traced = EffectLibrary.pass(
            "chart_series_lines",
            buffers: [.buffer(corners), .buffer(distances), .buffer(counts), .buffer(ribbons), .buffer(reduced.buckets), .value(page.geometry), .value(reduced.plan), .array(stated)],
            grid: .cooperative(MTLSize(width: lines.count, height: 1, depth: 1), simdgroups: 1))
        let filled = page.isPicked ? [] : try bands.map { band throws(RenderingError) in try self.filled(band, over: reduced, on: page) }
        return [reduced.pass] + filled + [traced, try inked(ribbons, runs: runs, of: reduced.plan, counts: counts, joints: corners, distances: distances, on: page, graph: graph)]
    }

    private func inked(
        _ ribbons: any MTLBuffer, runs: Int, of plan: chart_buckets, counts: any MTLBuffer, joints: any MTLBuffer, distances: any MTLBuffer, on page: ChartPage, graph: borrowing PassGraph
    ) throws(RenderingError) -> Pass {
        let firstDashes = lines.map(\.style.dashes.count).reductions(0, +)
        let strokes =
            zip(lines, firstDashes).map { line, first in line.stroke(line.width, firstDash: first) }
            + zip(lines, firstDashes).map { line, first in line.stroke(line.width + 2 * (line.halo?.width ?? 0), firstDash: first) }
        let paints = (lines.map(\.color) + lines.map { line in line.halo?.color ?? .zero }).map { color in
            var paint = vector_paint()
            paint.tint = page.encoded(color)
            return paint
        }
        let dashes = lines.flatMap(\.style.dashes)
        let gathers = !page.isPicked && lines.contains { line in line.color.w < 1 || line.halo.map { halo in halo.color.w < 1 } ?? false }
        func slot(_ slot: vector_ribbon_slot) -> Pass.Binding { .buffer(Int(slot.rawValue)) }
        let constants: FunctionConstants = [
            Int(vector_ribbon_constant_gathers.rawValue): .bool(gathers), Int(vector_ribbon_constant_identified.rawValue): .bool(page.isPicked),
            Int(vector_ribbon_constant_inked.rawValue): .bool(false)
        ]
        let shader = Pass.RenderShader.mesh(
            "vector_ribbon_mesh", object: "vector_ribbon_object", fragment: "vector_ribbon_fragment", library: .bundle(VectorScene.shaders), constants: constants,
            blendModes: [gathers ? .disabled : .premultipliedAlpha, .disabled, .disabled])
        let shared: [Pass.Binding: Pass.Argument] = [slot(vector_ribbon_slot_strokes): .array(strokes), slot(vector_ribbon_slot_view): .value(page.record.view(nearest: 0x1p-20))]
        let shaped: [Pass.Binding: Pass.Argument] = [
            slot(vector_ribbon_slot_paths): .array(lines.indices.map { index in plan.path(of: UInt32(index)) }), slot(vector_ribbon_slot_joints): .buffer(joints),
            slot(vector_ribbon_slot_distances): .buffer(distances)
        ]
        let painted: [Pass.Binding: Pass.Argument] = [
            slot(vector_ribbon_slot_dashes): .array(dashes.isEmpty ? [0] : dashes), slot(vector_ribbon_slot_paints): .array(paints), slot(vector_ribbon_slot_widths): .array([vector_width()])
        ]
        let commands = lines.indices.map { index in
            let own = [slot(vector_ribbon_slot_ribbons): Pass.Argument.buffer(ribbons, offset: index * runs * MemoryLayout<vector_ribbon>.stride)]
            return Pass.RenderCommand.mesh(
                shader, .indirect(arguments: counts, offset: index * 3 * MemoryLayout<UInt32>.stride), meshThreads: MTLSize(width: Int(vector_ribbon_group_pieces), height: 1, depth: 1),
                objectThreads: MTLSize(width: 1, height: 1, depth: 1), meshBindings: shaped, fragmentBindings: painted, sharedBindings: shared.merging(own) { _, own in own })
        }
        return try page.ribbons(gathering: gathers, label: "Chart.Lines", commands, graph: graph)
    }

    private func filled(_ band: Band, over reduced: ReducedSeries, on page: ChartPage) throws(RenderingError) -> Pass {
        let knots = band.colors.knots
        var record = unsafe chart_band()
        unsafe (record.frame, record.page, record.buckets, record.scale) = (page.geometry, page.record, reduced.plan, band.colors.scale)
        unsafe (record.upper, record.lower) = (UInt32(band.upper), band.lower.map { lower in UInt32(lower) } ?? chart_series_none)
        unsafe (record.level, record.opacity) = (Float(band.level - page.frame.up.origin), 1)
        unsafe record.colors = field_response(knots: field_knot_rows(first: nil, count: UInt32(knots.count), offset: 0), blend: band.colors.blend, measure: .value)
        return unsafe page.pass(
            "chart_band_vertex", "chart_band_fragment", instances: 1, bindings: [.buffer(0): .value(record), .buffer(1): .buffer(reduced.buckets), .buffer(2): .array(knots, accesses: [])],
            label: "Chart.Band")
    }
}

// --- [WAVEFORMS] -----------------------------------------------------------------------

extension WaveformLayer {
    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let reduced = try page.reduced([(across: .rows, up: samples)], by: bar + gap, graph: &graph)
        let (frame, count) = (page.frame, Int(reduced.plan.count))
        func column(_ path: PartialKeyPath<chart_bucket>, plus offset: Int = 0) throws(RenderingError) -> ChartColumn {
            let place = (MemoryLayout<chart_bucket>.offset(of: path) ?? 0) + offset
            return try ChartColumn(reduced.buckets, of: .float32, count: count, offset: place, stride: MemoryLayout<chart_bucket>.stride)
        }
        func bucket(_ value: Double) -> Double { (value - frame.across.origin) / Double(reduced.plan.size) - Double(reduced.plan.first) }
        let across = ChartAxis(from: bucket(frame.across.lowest), to: bucket(frame.across.highest))
        let (low, high) = (frame.up.lowest - frame.up.origin, frame.up.highest - frame.up.origin)
        func layer(from low: ChartColumn, to high: ChartColumn, colored colors: (SIMD4<Float>) -> SIMD4<Float>) -> BarLayer {
            let stops = [(0, played), (playhead, played), (playhead, remaining), (1, remaining)].map { share, color in ColorScale.Stop(share: held(share, in: 0...1), color: colors(color)) }
            let edge = chart_edge(corners: SIMD4(repeating: Float(bar) / 2), gap: SIMD2(Float(gap), 0), least: SIMD2(0, Float(page.area.height) / Float(page.target.height)))
            return BarLayer(
                BarLayer.Rows(across: (low: .rows, high: ChartColumn.rows.shifted(by: 1)), up: (low: low, high: high), color: ChartChannel(.number(0), scale: across.scale, stops: stops)),
                follow: .across, edge: edge)
        }
        let quiet = 1 - held(contrast, in: 0...1)
        let height = MemoryLayout<chart_sample>.offset(of: \.up) ?? 0
        let peaks = layer(from: try column(\.least, plus: height), to: try column(\.most, plus: height)) { color in SIMD4(color.lowHalf, SIMD2(color.z, color.w * quiet)) }
        let loud = layer(from: .number(0), to: try column(\.root_mean_square)) { color in
            let covered = color.w * quiet
            return SIMD4(color.lowHalf, SIMD2(color.z, covered < 1 ? (color.w - covered) / (1 - covered) : 0))
        }
        let (upright, turned) = (ChartFrame(across: across, up: ChartAxis(from: low, to: high)), ChartFrame(across: across, up: ChartAxis(from: -low, to: -high)))
        let drawn = try [(peaks, upright), (loud, upright), (loud, turned)].enumerated().map { index, member throws(RenderingError) in
            try member.0.passes(on: page.holding(member.1).instance(index), graph: &graph)
        }
        return [reduced.pass] + drawn.flatMap(\.self)
    }
}
