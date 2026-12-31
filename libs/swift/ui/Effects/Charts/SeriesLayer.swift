internal import Algorithms
internal import ChartsLayout
public import Color
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Encoding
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
        public var color: EffectColor = .theme(.primary)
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

// --- [REDUCTION]

extension SeriesLayer.Line {
    fileprivate var rows: ChartRows { ChartRows(across: across, up: up).joined() }
    fileprivate var isAnchored: Bool { style.taper == .zero && style.stations.isEmpty }

    fileprivate var stroke: VectorRibbons.Stroke {
        let held = medium.map { medium in medium.with { held in (held.spending, held.pooling) = isAnchored ? (0, .zero) : (medium.spending, medium.pooling) } }
        return VectorRibbons.Stroke(width: width, style: style, medium: held)
    }
}

extension SeriesLayer {
    private struct Path {
        let index: Int
        let line: Line
        let rows: ChartRows
        let stroke: VectorRibbons.Stroke
        let halo: VectorRibbons.Stroke?
        let ink: SIMD4<Float>
        let under: SIMD4<Float>?
        let isMonotone: Bool
        let isUniform: Bool

        init(_ line: Line, at index: Int, on page: ChartPage) {
            let (rows, frame) = (line.rows, page.geometry)
            func proved(_ column: ChartColumn, on axis: ChartAxis) -> ChartColumn.Projection? {
                column.projection(over: rows.count ?? 0, from: axis.origin).flatMap { proof in
                    axis.scale.period == 0 && [proof.range.lowerBound, proof.range.upperBound].allSatisfy { axis.scale.share(of: Float($0)).isFinite } ? proof : nil
                }
            }
            let (across, up) = (proved(rows.across, on: page.frame.across), proved(rows.up, on: page.frame.up))
            (self.index, self.line, self.rows, stroke, ink) = (index, line, rows, line.stroke, line.color.sRGB(in: page.context))
            halo = line.halo.map { halo in VectorRibbons.Stroke(width: line.width + 2 * halo.width, style: line.style) }
            under = line.halo?.color.sRGB(in: page.context)
            isMonotone = frame.layout == .rectangular && across?.isSorted == true
            isUniform = across?.isUniform == true && up?.isContinuous == true
        }

        var gathers: Bool { stroke.medium != nil || ink.w < 1 || (under?.w ?? 1) < 1 }
    }

    private struct Batch {
        struct Key: Hashable {
            let live: Set<ComputeEffectSession.Identity>
            let isSegmented: Bool
            let gathers: Bool
            let budget: UInt32
        }

        let key: Key
        let paths: [Path]
        let slices: [Range<Int>]
        let plan: chart_buckets
        let spans: [Range<Int>]
        let made: (joints: any MTLBuffer, distances: any MTLBuffer, counts: any MTLBuffer, runs: any MTLBuffer, paths: any MTLBuffer)

        func ribbons(of index: Int) -> Range<Int> { key.isSegmented ? spans[index].lowerBound / 2..<spans[index].upperBound / 2 : index * Int(plan.runs)..<(index + 1) * Int(plan.runs) }
    }

    private func groups(of paths: [Path]) -> [(key: Batch.Key, paths: [Path])] {
        let roots = bands.lazy.compactMap { band in band.lower.map { lower in (band.upper, lower) } }.reduce(Array(paths.indices)) { roots, pair -> [Int] in
            let (one, other) = (roots[pair.0], roots[pair.1])
            return roots.map { root in root == max(one, other) ? min(one, other) : root }
        }
        let sets = paths.grouped { path in roots[path.index] }.values.map { set -> (key: Batch.Key, paths: [Path]) in
            let (isSegmented, gathers) = (!set.allSatisfy(\.isUniform), set.contains(where: \.gathers))
            let pieces = VectorRibbons.Layers(set.map(\.stroke), beneath: set.compactMap(\.halo), gathers: gathers).maximumPieces
            let columns: [ChartColumn] = set.flatMap { path in [path.line.across, path.line.up] }
            let budget: UInt32 = isSegmented ? chart_most_buckets : min(chart_most_buckets, UInt32(pieces) / chart_joints_per_bucket)
            return (Batch.Key(live: Set(columns.filter(\.isLive).map(\.source)), isSegmented: isSegmented, gathers: gathers, budget: budget), set)
        }
        return sets.grouped { set in set.key }.map { key, sets -> (key: Batch.Key, paths: [Path]) in
            let paths: [Path] = sets.flatMap { set in set.paths }
            return (key, paths.sorted { one, other in one.index < other.index })
        }
    }

    private func reduced(_ key: Batch.Key, _ paths: [Path], on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> Batch {
        let buckets = chart_buckets(over: page.geometry, page: Float(page.pixelSize.width), most: key.budget, from: page.frame.across.origin)
        let rooms: [Int] = key.isSegmented ? paths.map { path in 2 * max(1, ((path.rows.count ?? 0) + 1) / 2) } : []
        let offsets: [Int] = key.isSegmented ? rooms.reductions(0, +) : []
        let total = offsets.last ?? 0
        try RenderingError.require(buckets.count > 0, .parameters)
        try RenderingError.require(count: total, within: 0...Int(UInt32.max) - 1, at: "lines", of: "rows in lines drawn together")
        let plan = buckets.with { plan in plan.samples = UInt32(total) }
        func room(_ role: chart_series_role) throws(RenderingError) -> any MTLBuffer {
            let bytes = plan.size(count: UInt32(paths.count), role: role)
            try RenderingError.require(bytes > 0 && bytes <= page.target.device.maxBufferLength, .parameters)
            return try graph.buffer(of: UInt8.self, count: bytes, label: "Chart.Series")
        }
        let made = (joints: try room(.joints), distances: try room(.distances), counts: try room(.counts), runs: try room(.runs), paths: try room(.paths))
        let size = Int(plan.pathCapacity(of: 0).joint_count)
        let bounds: [Int] = key.isSegmented ? offsets : (0...paths.count).map { index in index * size }
        let spans: [Range<Int>] = bounds.adjacentPairs().map { first, end in first..<end }
        let slices: [Range<Int>] = paths.indices.chunked { one, next in paths[one].index + 1 == paths[next].index }
        let templates = slices.flatMap { slice -> [vector_ribbon] in
            let halos: [Int] = paths[slice].map { path in path.halo == nil ? 0 : 1 }.reductions(slice.count, +)
            return slice.enumerated().map { pen, index -> vector_ribbon in
                let beneath = paths[index].halo == nil ? UInt32(vector_shape.absent_index) : UInt32(halos[pen])
                var ribbon = vector_ribbon()
                (ribbon.path, ribbon.stroke, ribbon.paint, ribbon.identity) = (UInt32(index), UInt32(pen), UInt32(pen), UInt32(paths[index].index + 1))
                (ribbon.beneath, ribbon.beneath_paint) = (beneath, beneath)
                return ribbon
            }
        }
        let sources = paths.flatMap { path in [path.line.across.source, path.line.up.source] }
        let identity = ComputeEffectSession.Identity(paths.map(\.index), sources, page.frame.across.projection, page.frame.up.projection, page.geometry.sweep < 0)
        let stream = try page.session.instance(paths[0].index).resources(of: Self.self, for: identity, in: graph) { _ in Pass.Plan.Stream() }
        let table = try page.frame.table(of: paths.map(\.rows), in: page.context)
        let rows = zip(table.rows, paths).map { rows, path in rows.with { rows in rows.anchored = path.line.isAnchored ? 1 : 0 } }
        let slots: Pass.Plan.Resource? = offsets.isEmpty ? nil : .array(offsets.map { first in UInt32(first) }, accesses: [])
        let reading: [chart_series_role: Pass.Plan.Resource?] = [.rows: .array(rows, accesses: table.reads), .lines: .array(templates, accesses: []), .offsets: slots]
        let writing: [chart_series_role: Pass.Plan.Resource] = [
            .joints: .buffer(made.joints), .distances: .buffer(made.distances), .counts: .buffer(made.counts), .runs: .buffer(made.runs), .paths: .buffer(made.paths)
        ]
        let drawing = chart_series_drawing(frame: page.geometry, buckets: plan, count: UInt32(paths.count))
        try graph.encode(Pass.Plan(unsafe chart_series_plan, drawing, size: .one, reading: reading, writing: writing, stream: stream, library: EffectLibrary.planLibrary))
        return Batch(key: key, paths: paths, slices: slices, plan: plan, spans: spans, made: made)
    }
}

// --- [DRAWING]

extension SeriesLayer {
    public var authoredColors: [EffectColor] { lines.map(\.color) + lines.compactMap(\.halo?.color) + bands.flatMap(\.colors.authoredColors) }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let pens = lines.flatMap { line in line.style.refusals + line.medium.refusals }
        return pens + bands.flatMap(\.colors.refusals) + paper.tooth.refusals
    }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        try RenderingError.require(count: lines.count, within: 0...Int(UInt16.max), at: "lines")
        try RenderingError.require(bands.allSatisfy { band in lines.indices.contains(band.upper) && band.lower.map(lines.indices.contains) ?? true }, .parameters)
        let paths = lines.enumerated().map { index, line in Path(line, at: index, on: page) }
        let batches = try groups(of: paths).map { key, paths throws(RenderingError) -> Batch in try reduced(key, paths, on: page, graph: &graph) }
        let locations = Dictionary(
            uniqueKeysWithValues: (bands.isEmpty ? [] : batches).enumerated().flatMap { batch, group in group.paths.enumerated().map { slot, path in (path.index, (batch: batch, slot: slot)) } })
        let parts: [(batch: Batch, slice: Range<Int>, first: Int)] = batches.flatMap { batch in batch.slices.map { slice in (batch, slice, batch.paths[slice.lowerBound].index) } }
        let fills = try bands.map { band throws(RenderingError) -> Pass in
            let upper = try RenderingError.require(locations[band.upper], or: .unmet(.parameters))
            let lower = band.lower.flatMap { line in locations[line]?.slot }
            return try fill(band, upper: upper.slot, lower: lower, in: batches[upper.batch], on: page)
        }
        let strokes = try parts.sorted { one, other in one.first < other.first }.map { batch, slice, _ throws(RenderingError) -> Pass in try stroked(slice, of: batch, on: page, graph: &graph) }
        return fills + strokes
    }

    private func fill(_ band: Band, upper: Int, lower: Int?, in batch: Batch, on page: ChartPage) throws(RenderingError) -> Pass {
        let table = try page.frame.table(beside: [ChartChannel(.number(0), on: band.colors)], in: page.context)
        let isMonotone = batch.key.isSegmented && batch.paths[upper].isMonotone && (lower.map { side in batch.paths[side].isMonotone } ?? true)
        let record = chart_band(
            frame: page.geometry, page: page.placement, buckets: batch.plan, monotone: isMonotone ? 1 : 0, color: table.channels[0], upper: UInt32(upper),
            lower: lower.map(UInt32.init) ?? chart_series_none, level: Float(band.level - page.frame.up.origin), opacity: 1
        ).held
        return page.drawn(unsafe chart_band_plan, record, by: table, reading: [.paths: .buffer(batch.made.paths), .joints: .buffer(batch.made.joints)])
    }

    private func stroked(_ slice: Range<Int>, of batch: Batch, on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> Pass {
        let (paths, stride) = (batch.paths[slice], MemoryLayout<vector_ribbon>.stride)
        let slices = slice.map { index -> VectorRibbons.Slice in
            let (ribbons, joints) = (batch.ribbons(of: index), batch.spans[index].count)
            return VectorRibbons.Slice(
                ribbons: .buffer(batch.made.runs, offset: ribbons.lowerBound * stride, length: ribbons.count * stride),
                grid: .indirect(arguments: batch.made.counts, offset: index * 3 * MemoryLayout<UInt32>.stride), pieces: (longest: joints, total: joints))
        }
        let (halos, unders) = (paths.compactMap(\.halo), paths.compactMap(\.under))
        let drawing = VectorRibbons(
            strokes: paths.map(\.stroke) + halos, paints: (paths.map(\.ink) + unders).map(page.ink),
            joined: VectorRibbons.Joined(paths: .buffer(batch.made.paths), joints: .buffer(batch.made.joints), distances: .buffer(batch.made.distances)), view: page.placement.view(nearest: 0x1p-20),
            page: page.sheet(of: paper), heights: paper.heights, gathers: batch.key.gathers, hasHalos: !halos.isEmpty)
        return try drawing.pass(slices, into: page.target, label: "Chart.Lines", graph: &graph)
    }
}

// --- [READING]

extension SeriesLayer {
    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let found = try await Array(lines.enumerated()).concurrentMap { index, line async throws(RenderingError) in try await line.hit(by: pointer, named: index) }
        return found.reversed().firstNonNil(\.self)
    }

    public func samples(at across: Double, on renderer: Renderer? = nil) async throws(RenderingError) -> [ChartHit?] {
        switch (across.isFinite, lines.isEmpty) {
        case (_, true): return []
        case (false, false): return Array(repeating: nil, count: lines.count)
        case (true, false):
            let ring = try renderer.orShared().offscreenRing()
            return try await Array(lines.enumerated()).concurrentMap { index, line async throws(RenderingError) in try await line.sample(at: across, named: index, using: ring) }
        }
    }
}

extension SeriesLayer.Line {
    fileprivate func hit(by pointer: ChartPointer, named index: Int) async throws(RenderingError) -> ChartHit? {
        let (rows, geometry, origin, point) = (rows, pointer.geometry, pointer.frame.origin, SIMD2(Float(pointer.place.x), Float(pointer.place.y)))
        let across = try await rows.across.reader(using: pointer.ring)
        let up = try await rows.up.reader(using: pointer.ring)
        let pens: [(color: EffectColor, width: Float)] = [(color: color, width: width)] + (halo.map { halo in [(color: halo.color, width: width + 2 * halo.width)] } ?? [])
        let half: Double? = pens.filter { pen in pen.color.sRGB(in: pointer.context).w > 0 }.map { pen in Double(pen.width) / 2 }.max()
        let reach: Double = pointer.reach + (half ?? 0)
        @Sendable func place(_ row: Int) -> SIMD2<Float>? {
            let point = across(row, origin.x).flatMap { x in up(row, origin.y).map { y in geometry.place(across: Float(x), up: Float(y)) } }
            return point.flatMap { point in point.x.isFinite && point.y.isFinite ? point : nil }
        }
        @Sendable func nearest(_ row: Int) -> (sample: Int, away: Double)? {
            place(row).map { start in
                let next = row + 1 < rows.range.count ? place(row + 1) : nil
                let way: SIMD2<Float> = next.map { next in next - start } ?? .zero
                let share: Float = simd_clamp(simd_dot(point - start, way) / max(simd_dot(way, way), .leastNormalMagnitude), 0, 1)
                return (share < 0.5 || next == nil ? row : row + 1, max(0, Double(simd_distance(point, start + share * way)) - (half ?? 0)))
            }
        }
        let isStraight = geometry.layout == .rectangular && geometry.across.period == 0
        let window = [-reach, reach].map { away in Double(geometry.values(right: point.x + Float(away), down: point.y).x) }
        let held = half == nil ? 0..<0 : rows.near(isStraight ? window : [], of: { row in across(row, origin.x) }, from: origin.x)
        let row = try await pointer.nearest(in: held, nearest)?.sample
        return row.flatMap { row in across(row, 0).flatMap { x in up(row, 0).map { y in hit(named: index, row: row, of: rows, at: SIMD2(x, y)) } } }
    }

    fileprivate func sample(at value: Double, named index: Int, using ring: FrameRing) async throws(RenderingError) -> ChartHit? {
        let rows = rows
        let across = try await rows.across.reader(using: ring)
        func offset(_ row: Int) -> Double? { across(row, value) }
        let nearest = rows.near([0], of: offset, from: value).reversed().min { one, other in
            let (a, b) = (offset(one) ?? .infinity, offset(other) ?? .infinity)
            return a == b && a != 0 ? (across(one, 0) ?? .infinity) * (a < 0 ? -1 : 1) < (across(other, 0) ?? .infinity) * (b < 0 ? -1 : 1) : abs(a) < abs(b)
        }
        let up = try await rows.up.reader(using: ring)
        return nearest.flatMap { row in across(row, 0).flatMap { x in up(row, 0).map { y in hit(named: index, row: row, of: rows, at: SIMD2(x, y)) } } }
    }

    private func hit(named index: Int, row: Int, of rows: ChartRows, at place: SIMD2<Double>) -> ChartHit {
        ChartHit(item: index, row: rows.range.lowerBound + row, across: place.x...place.x, up: place.y...place.y, value: place.y)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartRows {
    fileprivate func near(_ places: [Double], of column: (Int) -> Double?, from origin: Double) -> Range<Int> {
        let held = 0..<range.count
        switch (places.min(), places.max(), across.projection(over: held.count, from: origin)) {
        case (let low?, let high?, let proof?) where proof.isContinuous && proof.isSorted && places.allSatisfy(\.isFinite):
            let first = held.partitioningIndex { row in proof.rises ? (column(row) ?? .nan) >= low : (column(row) ?? .nan) <= high }
            let end = held.partitioningIndex { row in proof.rises ? (column(row) ?? .nan) > high : (column(row) ?? .nan) < low }
            return max(first - 1, 0)..<min(max(first, end) + 1, held.upperBound)
        default: return held
        }
    }
}

extension ChartPage {
    func sheet(of paper: SeriesLayer.Paper) -> vector_page {
        func zero(of axis: ChartAxis, from start: Double, over length: Double) -> Double {
            let scale = axis.scale
            let (low, high) = scale.transfer == .linear ? (axis.lowest, axis.highest) : (Double(scale.coordinate(of: scale.lowest)), Double(scale.coordinate(of: scale.highest)))
            return (low == high ? start + length / 2 : start - low / (high - low) * length).truncatingRemainder(dividingBy: 0x1p17)
        }
        let corner =
            switch frame.layout {
            case .rectangular: SIMD2(zero(of: frame.across, from: area.minX, over: area.width), zero(of: frame.up, from: area.maxY, over: -area.height))
            case .round: SIMD2(Double(area.midX), Double(area.midY))
            }
        return vector_page(
            origin: packed_float3(x: Float(corner.x), y: Float(corner.y), z: 0), across: packed_float3(x: paper.point, y: 0, z: 0), down: packed_float3(x: 0, y: paper.point, z: 0), unit: paper.point,
            space: .drawing, tooth: paper.tooth)
    }
}
