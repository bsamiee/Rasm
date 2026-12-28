internal import Algorithms
internal import ChartsLayout
internal import Concurrency
internal import CoreGraphics
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import Vector
public import VectorLayout
internal import simd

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
        public var tooth: shading_paper_tooth = .copy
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

// --- [REDUCTION] -----------------------------------------------------------------------

extension SeriesLayer.Line {
    fileprivate var rows: ChartRows { ChartRows(across: across, up: up).joined() }

    private var isAnchored: Bool { style.start.taper == 0 && style.end.taper == 0 && style.widths.isEmpty }

    fileprivate func stroke(widened: Float, isEven: Bool = false) -> VectorRibbons.Stroke {
        let held = medium.map { medium in medium.with { held in (held.spending, held.pooling) = isAnchored ? (0, .zero) : (medium.spending, medium.pooling) } }
        return VectorRibbons.Stroke(width: width + 2 * widened, style: style, medium: isEven ? nil : held)
    }

    fileprivate static func record(_ line: Self, reading rows: chart_rows) -> chart_rows { rows.with { rows in rows.anchored = line.isAnchored ? 1 : 0 } }
}

extension ChartPage {
    fileprivate func reduced(
        _ lines: [SeriesLayer.Line], over plan: chart_buckets, making roles: [chart_series_role], ribbons: [vector_ribbon]? = nil, following stream: Pass.Plan.Stream? = nil, graph: inout PassGraph
    ) throws(RenderingError) -> [any MTLBuffer] {
        let table = table(of: lines.map(\.rows))
        let drawing = chart_series_drawing(frame: geometry, buckets: plan, count: UInt32(lines.count))
        let made = try roles.map { role throws(RenderingError) in try graph.buffer(of: UInt8.self, count: plan.size(count: drawing.count, role: role), label: "Chart.Series") }
        let reading: [chart_series_role: Pass.Plan.Resource?] = [
            .rows: .array(zip(lines, table.rows).map(SeriesLayer.Line.record), accesses: table.reads), .lines: ribbons.map { ribbons in .array(ribbons, accesses: []) }
        ]
        try graph.encode(
            Pass.Plan(
                unsafe chart_series_plan, drawing, size: .one, reading: reading, writing: Dictionary(uniqueKeysWithValues: zip(roles, made.map { buffer in Pass.Plan.Resource.buffer(buffer) })),
                stream: stream, library: .bundle(EffectLibrary.bundle)))
        return made
    }

    func sheet(of paper: SeriesLayer.Paper) -> vector_page {
        func zero(of axis: ChartAxis, from start: Double, over length: Double) -> Double {
            let scale = axis.scale
            let (low, high) = scale.transfer == .linear ? (axis.lowest, axis.highest) : (Double(scale.coordinate(of: scale.lowest)), Double(scale.coordinate(of: scale.highest)))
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
        let layers: UInt32 = (gathers ? 2 : 1) * (isHaloed ? 2 : 1)
        let ribbons = lines.enumerated().map { index, line in
            let (own, beneath) = (UInt32(index), line.halo == nil ? UInt32(vector_shape.absent_index) : UInt32(lines.count + index))
            var ribbon = vector_ribbon()
            (ribbon.path, ribbon.stroke, ribbon.paint, ribbon.identity, ribbon.beneath, ribbon.beneath_paint) = (own, own, own, own + 1, beneath, beneath)
            return ribbon
        }
        let pieces: UInt32 = vector_ribbon_group_limit * vector_ribbon_group_pieces / layers
        let plan = chart_buckets(
            over: page.geometry, page: Float(page.pixel), most: min(chart_most_buckets, pieces / chart_joints_per_bucket - 1), from: page.frame.across.origin)
        let stream = try page.session.resources(of: Self.self, for: lines.count, in: graph) { _ in Pass.Plan.Stream() }
        let made = try page.reduced(lines, over: plan, making: [.buckets, .joints, .distances, .counts, .runs], ribbons: ribbons, following: stream, graph: &graph)
        let paths = lines.indices.map { index in plan.path(of: UInt32(index)) }
        let pens: [VectorRibbons.Stroke] = lines.map { line in line.stroke(widened: 0) }
        let parting: [VectorRibbons.Stroke] = lines.map { line in line.stroke(widened: line.halo?.width ?? 0, isEven: true) }
        let around: [SIMD4<Float>] = halos.map { halo in halo ?? .zero }
        let drawing = VectorRibbons(
            strokes: pens + parting, paints: (inks + around).map(page.ink),
            joined: VectorRibbons.Joined(paths: .array(paths), joints: .buffer(made[1]), distances: .buffer(made[2])), view: page.placement.view(nearest: 0x1p-20), page: page.sheet(of: paper),
            heights: paper.heights, gathers: gathers)
        let parts = lines.indices.map { index in
            (
                ribbons: Pass.Argument.buffer(made[4], offset: index * Int(plan.runs) * MemoryLayout<vector_ribbon>.stride),
                grid: Pass.MeshGrid.indirect(arguments: made[3], offset: index * 3 * MemoryLayout<UInt32>.stride)
            )
        }
        let filled = bands.map { band in
            let table = page.table(beside: [ChartChannel(.number(0), on: band.colors)])
            let record = chart_band(
                frame: page.geometry, page: page.placement, buckets: plan, color: table.channels[0], upper: UInt32(band.upper), lower: band.lower.map { lower in UInt32(lower) } ?? chart_series_none,
                level: Float(band.level - page.frame.up.origin), opacity: 1
            ).held
            return page.drawn(unsafe chart_band_plan, record, by: table, reading: [.buckets: .buffer(made[0])])
        }
        return filled + [try drawing.pass(parts, into: page.target, label: "Chart.Lines", graph: &graph)]
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let found = try await Array(lines.enumerated()).concurrentMap { index, line async throws(RenderingError) -> ChartHit? in
            let (geometry, point, half) = (pointer.geometry, SIMD2(Float(pointer.place.x), Float(pointer.place.y)), Double(line.width) / 2)
            let near = try await line.samples(by: pointer, within: pointer.reach + half)
            let row = try await pointer.nearest(in: near.rows) { row in
                near.values(row).map { values in
                    let start = geometry.place(across: values.x, up: values.y)
                    let way = near.values(row + 1).map { next in geometry.place(across: next.x, up: next.y) - start } ?? .zero
                    let share = simd_clamp(simd_dot(point - start, way) / max(simd_dot(way, way), .leastNormalMagnitude), 0, 1)
                    return max(Double(simd_distance(point, start + share * way)) - half, 0)
                }
            }
            return row == nil ? nil : try await line.hit(at: pointer.values.x, named: index, on: pointer.renderer)
        }
        return found.last { hit in hit != nil } ?? nil
    }

    public func samples(at across: Double, on renderer: Renderer? = nil) async throws(RenderingError) -> [ChartHit?] {
        let renderer = try renderer.orShared()
        return try await Array(lines.enumerated()).concurrentMap { index, line async throws(RenderingError) in try await line.hit(at: across, named: index, on: renderer) }
    }
}

extension SeriesLayer.Line {
    fileprivate func samples(by pointer: ChartPointer, within reach: Double) async throws(RenderingError) -> (rows: Range<Int>, values: @Sendable (Int) -> SIMD2<Float>?) {
        let (rows, geometry, origin) = (rows, pointer.geometry, pointer.frame.origin)
        let (across, up, held) = (try await rows.across.reader(on: pointer.renderer), try await rows.up.reader(on: pointer.renderer), 0..<(rows.count ?? 0))
        let (share, beside) = (geometry.shares(right: Float(pointer.place.x), down: Float(pointer.place.y)).x, Float(reach) / geometry.lengths.x)
        let ends = [share - beside, share + beside].map { share in Double(geometry.across.value(at: share)) + origin.x }
        let first = held.partitioningIndex { row in (across(row) ?? .infinity) >= min(ends[0], ends[1]) }
        let last = held.partitioningIndex { row in (across(row) ?? .infinity) > max(ends[0], ends[1]) }
        let start = max(first - 1, 0)
        return (start..<max(start, last), { row in held.contains(row) ? across(row).flatMap { x in up(row).map { y in SIMD2<Float>(SIMD2(x, y) - origin) } } : nil })
    }

    fileprivate func hit(at value: Double, named index: Int, on renderer: Renderer) async throws(RenderingError) -> ChartHit? {
        let rows = rows
        let (across, up, held) = (try await rows.across.reader(on: renderer), try await rows.up.reader(on: renderer), 0..<(rows.count ?? 0))
        func away(_ row: Int) -> Double { abs((across(row) ?? .infinity) - value) }
        let after = held.partitioningIndex { row in (across(row) ?? .infinity) >= value }
        let nearest = [after, after - 1].filter(held.contains).min { one, other in away(one) < away(other) }
        return nearest.flatMap { row in across(row).flatMap { across in up(row).map { up in ChartHit(item: index, row: row, across: across...across, up: up...up, value: up) } } }
    }
}

// --- [WAVEFORMS] -----------------------------------------------------------------------

extension WaveformLayer {
    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let (frame, scale) = (page.frame, page.frame.across.scale)
        let plan = chart_buckets(over: page.geometry, page: Float(bar + gap), most: chart_most_buckets, from: frame.across.origin)
        let buckets = try page.reduced([SeriesLayer.Line(samples)], over: plan, making: [.buckets], graph: &graph)[0]
        func column(_ member: PartialKeyPath<chart_bucket>) throws(RenderingError) -> ChartColumn { try ChartColumn(buckets, member: member, count: Int(plan.count)) }
        func bucket(_ value: Float) -> Double { Double(scale.coordinate(of: value) / plan.size - plan.first) }
        let across = ChartAxis(from: bucket(scale.lowest), to: bucket(scale.highest))
        let (head, quiet) = (min(max(playhead, 0), 1), 1 - contrast)
        let (past, ahead) = (played.sRGB(in: page.context), remaining.sRGB(in: page.context))
        func layer(from low: ChartColumn, to high: ChartColumn, colored colors: (SIMD4<Float>) -> SIMD4<Float>) -> BarLayer {
            let ends: [(share: Float, color: SIMD4<Float>)] = [(0, past), (head, past), (head, ahead), (1, ahead)]
            let stops = ends.map { end in ColorScale.Stop(share: end.share, color: .light(colors(end.color))) }
            let rows = ChartRows(up: low, acrossEnd: ChartColumn.rows.shifted(by: 1), upEnd: high, color: ChartChannel(.number(0), on: ColorScale(scale: across.scale, stops: stops, blend: .linear)))
            return BarLayer(rows, follow: .across, edge: chart_edge(corners: SIMD4(repeating: Float(bar) / 2), gap: SIMD2(Float(gap), 0), least: SIMD2(0, Float(page.pixel))))
        }
        let peaks = layer(from: try column(\.least.up), to: try column(\.most.up)) { color in color.faded(by: quiet) }
        let loud = layer(from: .number(-frame.up.origin), to: try column(\.root_mean_square)) { color in
            let open: Float = 1 - color.w * quiet
            return color.faded(by: open > 0 ? contrast / open : 0)
        }
        let turned = frame.up.scale.with { scale in (scale.lowest, scale.highest, scale.middle) = (-scale.lowest, -scale.highest, -scale.middle) }
        let bars = [(layer: peaks, up: frame.up.scale), (layer: loud, up: frame.up.scale), (layer: loud, up: turned)]
        return try bars.map { bar throws(RenderingError) in
            try bar.layer.passes(on: page.holding(ChartFrame(across: across, up: ChartAxis(bar.up), layout: frame.layout)), graph: &graph)
        }.flatMap(\.self)
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let line = SeriesLayer.Line(samples)
        let near = try await line.samples(by: pointer, within: (bar + gap) / 2)
        let start = SIMD2<Float>(SIMD2(pointer.values.x, 0) - pointer.frame.origin)
        let parts = try await pointer.folded(over: near.rows, from: (low: start, high: start)) { held, row in
            near.values(row).map { values in (low: simd_min(held.low, values), high: simd_max(held.high, values)) } ?? held
        }
        let whole = parts.reduce((low: start, high: start)) { one, other in (low: simd_min(one.low, other.low), high: simd_max(one.high, other.high)) }
        let isPointed = !parts.isEmpty && pointer.geometry.distance(from: pointer.place, to: whole.low, whole.high) <= pointer.reach
        return isPointed ? try await line.hit(at: pointer.values.x, named: 0, on: pointer.renderer) : nil
    }
}
