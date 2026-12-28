internal import ChartsLayout
internal import Concurrency
internal import CoreGraphics
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import Vector
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SeriesLayer: ChartLayer {
    @MemberwiseInit(.public) public struct Halo: Equatable, Sendable {
        public var width: Float
        public var color: EffectColor
    }

    @MemberwiseInit(.public) public struct Line: Equatable, Sendable {
        @Init(label: "_") public var up: ChartColumn
        public var across: ChartColumn = .rows
        public var width: Float = 2
        public var style: VectorStrokeStyle = .standard
        public var medium: vector_medium? = nil
        public var color: EffectColor = .theme(\.primaryInk)
        public var halo: Halo? = nil
    }

    @MemberwiseInit(.public) public struct Band: Equatable, Sendable {
        public var upper: Int
        public var lower: Int? = nil
        public var level: Double = 0
        public var colors: ColorScale
    }

    @MemberwiseInit(.public) public struct Paper: Equatable, Sendable {
        public var tooth: paper_tooth = .copy
        public var heights: (any MTLTexture)? = nil
        public var point: Float = 0.0254 / 72

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.tooth, rhs.tooth) && lhs.heights === rhs.heights && lhs.point == rhs.point }
    }

    @Init(label: "_") public var lines: [Line]
    public var bands: [Band] = []
    public var paper: Paper = Paper()
}

@MemberwiseInit(.public) public struct WaveformLayer: ChartLayer {
    @Init(label: "_") public var samples: ChartColumn
    public var bar: Double = 3
    public var gap: Double = 1
    public var playhead: Float = 0
    public var played: EffectColor
    public var remaining: EffectColor
    public var contrast: Float = 0.35
}

private struct ReducedSeries {
    let plan: chart_buckets
    let results: [chart_series_role: any MTLBuffer]
}

// --- [REDUCTION] -----------------------------------------------------------------------

extension SeriesLayer.Line {
    fileprivate var columns: (across: ChartColumn, up: ChartColumn) { (across.counted(along: up), up.counted(along: across)) }

    fileprivate var count: Int { [across.count, up.count].compactMap(\.self).min() ?? 0 }

    fileprivate var isAnchored: Bool { style.start.taper == 0 && style.end.taper == 0 && style.widths.isEmpty }
}

extension ChartPage {
    fileprivate func reduced(
        _ lines: [SeriesLayer.Line], by size: Double, most: Int = Int(chart_most_buckets), making roles: [chart_series_role], ribbons: [vector_ribbon] = [], following stream: Pass.Plan.Stream? = nil,
        graph: inout PassGraph
    ) throws(RenderingError) -> ReducedSeries {
        let plan = chart_buckets(over: geometry, page: Float(size), most: UInt32(most), from: frame.across.origin)
        let columns = lines.map(\.columns)
        let series = zip(lines, columns).map { line, columns in
            chart_series(
                across: columns.across.measured(from: frame.across.origin), up: columns.up.measured(from: frame.up.origin), rows: UInt32(line.count), anchored: line.isAnchored ? 1 : 0)
        }
        let joints = Int(plan.count) * Int(chart_joints_per_bucket)
        let results = try roles.map { role throws(RenderingError) in
            let bytes =
                switch role {
                case .buckets: Int(plan.count) * MemoryLayout<chart_bucket>.stride
                case .joints: joints * MemoryLayout<vector_joint>.stride
                case .distances: joints * MemoryLayout<Float>.stride
                case .counts: 3 * MemoryLayout<UInt32>.stride
                case .runs: Int(plan.runs) * MemoryLayout<vector_ribbon>.stride
                case .anchors: Int(chart_anchors_per_line) * MemoryLayout<chart_anchor>.stride
                }
            return (role, try graph.buffer(of: UInt8.self, count: lines.count * bytes, label: "Chart.Series"))
        }
        let held = Dictionary(uniqueKeysWithValues: results)
        try graph.encode(
            Pass.Plan(
                size: SIMD2(1, 1), writing: held.mapValues { buffer in .buffer(buffer) }, stream: stream, library: .bundle(EffectLibrary.bundle),
                reaching: columns.flatMap { columns in columns.across.buffers + columns.up.buffers }
            ) { [geometry] request, storage, size, refusal in
                series.withUnsafeBufferPointer { series in
                    ribbons.withUnsafeBufferPointer { ribbons in
                        let drawing = unsafe chart_series_drawing(frame: geometry, buckets: plan, count: UInt32(series.count), series: series.baseAddress, lines: ribbons.baseAddress)
                        return withUnsafePointer(to: drawing) { drawing in unsafe chart_series_plan(drawing, request, storage, size, refusal) }
                    }
                }
            })
        return ReducedSeries(plan: plan, results: held)
    }

    func sheet(of paper: SeriesLayer.Paper) -> vector_page {
        func zero(of axis: ChartAxis, from start: Double, over length: Double) -> Double {
            let scale = axis.scale
            let (low, high) = axis.transfer == .linear ? (axis.lowest, axis.highest) : (Double(scale.coordinate(of: scale.lowest)), Double(scale.coordinate(of: scale.highest)))
            return (start - low / (high - low) * length).truncatingRemainder(dividingBy: 0x1p17)
        }
        let corner =
            switch frame.layout {
            case .rectangular: SIMD2(zero(of: frame.across, from: area.minX, over: area.width), zero(of: frame.up, from: area.maxY, over: -area.height))
            case .round: SIMD2(Double(area.midX), Double(area.midY))
            }
        return vector_page(
            origin: packed_float3(x: Float(corner.x), y: Float(corner.y), z: 0), across: packed_float3(x: paper.point, y: 0, z: 0), down: packed_float3(x: 0, y: paper.point, z: 0),
            unit: paper.point, space: .drawing, tooth: paper.tooth)
    }
}

// --- [LINES] ---------------------------------------------------------------------------

extension SeriesLayer {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let pens = lines.flatMap { line in line.style.refusals + line.medium.refusals }
        return pens + bands.flatMap(\.colors.scale.refusals) + paper.tooth.refusals
    }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] { lines.isEmpty ? [] : try drawn(on: page, graph: &graph) }

    private func drawn(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        try RenderingError.require(bands.allSatisfy { band in lines.indices.contains(band.upper) && band.lower.map(lines.indices.contains) ?? true }, .parameters)
        let inks = lines.map { line in line.color.sRGB(in: page.context) }
        let halos = lines.map { line in line.halo?.color.sRGB(in: page.context) }
        let tints: [SIMD4<Float>] = inks + halos.compactMap(\.self)
        let gathers = lines.contains { line in line.medium != nil } || tints.contains { ink in ink.w < 1 }
        let isHaloed = lines.contains { line in line.halo != nil }
        let layers: Int = (gathers ? 2 : 1) * (isHaloed ? 2 : 1)
        let pieces = Int(vector_ribbon_group_limit) * Int(vector_ribbon_group_pieces) / layers
        let ribbons = lines.enumerated().map { index, line in
            var ribbon = vector_ribbon()
            (ribbon.path, ribbon.stroke, ribbon.paint, ribbon.identity) = (UInt32(index), UInt32(index), UInt32(index), UInt32(index + 1))
            let beneath = line.halo == nil ? UInt32(vector_shape.absentIndex) : UInt32(lines.count + index)
            (ribbon.beneath, ribbon.beneath_paint) = (beneath, beneath)
            return ribbon
        }
        let stream = try page.isNumbered ? nil : page.session.resources(of: Self.self, for: lines.count, in: graph) { _ in Pass.Plan.Stream() }
        let reduced = try page.reduced(
            lines, by: page.pixel, most: min(Int(chart_most_buckets), pieces / Int(chart_joints_per_bucket) - 1), making: [.buckets, .joints, .distances, .counts, .runs], ribbons: ribbons,
            following: stream, graph: &graph)
        switch (reduced.results[.joints], reduced.results[.distances], reduced.results[.counts], reduced.results[.runs], reduced.results[.buckets]) {
        case (let joints?, let distances?, let counts?, let runs?, let buckets?):
            let paths = lines.indices.map { index in reduced.plan.path(of: UInt32(index)) }
            let pens: [VectorRibbons.Stroke] = lines.map { line in line.stroke(widened: 0) }
            let parting: [VectorRibbons.Stroke] = lines.map { line in line.stroke(widened: line.halo?.width ?? 0, isEven: true) }
            let around: [SIMD4<Float>] = halos.map { halo in halo ?? .zero }
            let drawing = VectorRibbons(
                strokes: pens + parting, paints: (inks + around).map(page.ink),
                joined: VectorRibbons.Joined(paths: .array(paths), joints: .buffer(joints), distances: .buffer(distances)), view: page.placement.view(nearest: 0x1p-20), page: page.sheet(of: paper),
                heights: paper.heights, gathers: gathers)
            let parts = lines.indices.map { index in
                (
                    ribbons: Pass.Argument.buffer(runs, offset: index * Int(reduced.plan.runs) * MemoryLayout<vector_ribbon>.stride),
                    grid: Pass.MeshGrid.indirect(arguments: counts, offset: index * 3 * MemoryLayout<UInt32>.stride)
                )
            }
            let filled = page.isNumbered ? [] : bands.map { band in self.filled(band, over: buckets, by: reduced.plan, on: page) }
            return filled + [try drawing.pass(parts, into: page.target, naming: page.numbers, label: "Chart.Lines", graph: &graph)]
        default: throw .unmet(.requiredInput)
        }
    }

    private func filled(_ band: Band, over buckets: any MTLBuffer, by plan: chart_buckets, on page: ChartPage) -> Pass {
        let knots = band.colors.knots(in: page.context)
        var record = unsafe chart_band()
        unsafe (record.frame, record.page, record.buckets, record.scale) = (page.geometry, page.placement, plan, band.colors.scale)
        unsafe (record.upper, record.lower) = (UInt32(band.upper), band.lower.map { lower in UInt32(lower) } ?? chart_series_none)
        unsafe (record.level, record.opacity) = (Float(band.level - page.frame.up.origin), 1)
        unsafe record.colors = field_response(of: knots, blend: band.colors.blend)
        return unsafe page.pass(
            "chart_band_vertex", "chart_band_fragment", .primitives(.triangleStrip, vertexCount: 4),
            bindings: [.buffer(0): .value(record.held), .buffer(1): .buffer(buckets), .buffer(2): .array(knots, accesses: [])], label: "Chart.Band")
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        switch pointer.drawn {
        case let line? where lines.indices.contains(line): try await lines[line].hit(at: pointer.values.x, named: line, on: pointer.renderer)
        case nil, .some: nil
        }
    }

    public func samples(at across: Double, on renderer: Renderer? = nil) async throws(RenderingError) -> [ChartHit?] {
        let renderer =
            switch renderer {
            case let renderer?: renderer
            case nil: try Renderer.shared
            }
        return try await Array(lines.enumerated()).concurrentMap { index, line async throws(RenderingError) in try await line.hit(at: across, named: index, on: renderer) }
    }
}

extension SeriesLayer.Line {
    fileprivate func stroke(widened: Float, isEven: Bool = false) -> VectorRibbons.Stroke {
        let held = medium.map { medium in
            var held = medium
            (held.spending, held.pooling) = isAnchored ? (0, .zero) : (medium.spending, medium.pooling)
            return held
        }
        return VectorRibbons.Stroke(width: width + 2 * widened, style: style, medium: isEven ? nil : held)
    }

    fileprivate func hit(at value: Double, named index: Int, on renderer: Renderer) async throws(RenderingError) -> ChartHit? {
        let columns = columns
        switch try await columns.across.row(nearest: value, of: count, on: renderer) {
        case let row?:
            let (across, up) = (try await columns.across.number(at: row, on: renderer), try await columns.up.number(at: row, on: renderer))
            return across.flatMap { across in up.map { up in ChartHit(item: index, row: row, across: across...across, up: up...up, value: up) } }
        case nil: return nil
        }
    }
}

// --- [WAVEFORMS] -----------------------------------------------------------------------

extension WaveformLayer {
    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let line = SeriesLayer.Line(samples)
        let reduced = try page.reduced([line], by: bar + gap, making: [.buckets], graph: &graph)
        let (frame, count) = (page.frame, Int(reduced.plan.count))
        func column(_ path: PartialKeyPath<chart_bucket>, plus offset: Int = 0) throws(RenderingError) -> ChartColumn? {
            let place = (MemoryLayout<chart_bucket>.offset(of: path) ?? 0) + offset
            return try reduced.results[.buckets].map { buckets throws(RenderingError) in
                try ChartColumn(buckets, of: .float32, count: count, offset: place, stride: MemoryLayout<chart_bucket>.stride)
            }
        }
        let scale = frame.across.scale
        func bucket(_ value: Float) -> Double { Double(scale.coordinate(of: value) / reduced.plan.size - reduced.plan.first) }
        let across = ChartAxis(from: bucket(scale.lowest), to: bucket(scale.highest))
        let head = min(max(playhead, 0), 1)
        let (past, ahead) = (played.sRGB(in: page.context), remaining.sRGB(in: page.context))
        func layer(from low: ChartColumn, to high: ChartColumn, colored colors: (SIMD4<Float>) -> SIMD4<Float>) -> BarLayer {
            let ends: [(share: Float, color: SIMD4<Float>)] = [(0, past), (head, past), (head, ahead), (1, ahead)]
            let stops = ends.map { end in ColorScale.Stop(share: end.share, color: .light(colors(end.color))) }
            let edge = chart_edge(corners: SIMD4(repeating: Float(bar) / 2), gap: SIMD2(Float(gap), 0), least: SIMD2(0, Float(page.pixel)))
            return BarLayer(
                BarLayer.Rows(across: (low: .rows, high: ChartColumn.rows.shifted(by: 1)), up: (low: low, high: high), color: ChartChannel(.number(0), scale: across.scale, stops: stops)),
                follow: .across, edge: edge)
        }
        let quiet = 1 - contrast
        let height = MemoryLayout<chart_sample>.offset(of: \.up) ?? 0
        switch (try column(\.least, plus: height), try column(\.most, plus: height), try column(\.root_mean_square)) {
        case (let least?, let most?, let loudness?):
            let peaks = layer(from: least, to: most) { color in color.faded(by: quiet) }
            let loud = layer(from: .number(-frame.up.origin), to: loudness) { color in
                let open: Float = 1 - color.w * quiet
                return color.faded(by: open > 0 ? contrast / open : 0)
            }
            let (low, high) = (frame.up.lowest - frame.up.origin, frame.up.highest - frame.up.origin)
            let (upright, turned) = (ChartFrame(across: across, up: ChartAxis(from: low, to: high)), ChartFrame(across: across, up: ChartAxis(from: -low, to: -high)))
            return try [(peaks, upright), (loud, upright), (loud, turned)].enumerated().map { index, member throws(RenderingError) in
                try member.0.passes(on: page.holding(member.1).instance(index), graph: &graph)
            }.flatMap(\.self)
        default: throw .unmet(.requiredInput)
        }
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        switch pointer.drawn {
        case .some: try await SeriesLayer.Line(samples).hit(at: pointer.values.x, named: 0, on: pointer.renderer)
        case nil: nil
        }
    }
}
