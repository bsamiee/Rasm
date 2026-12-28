public import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ChartCells: Equatable, Sendable {
    public enum Measure: Equatable, Sendable {
        case count
        case value(ChartColumn, chart_statistic)
        case categories(ChartColumn, colors: [EffectColor])
    }

    public var size: Double = 12
    public var shape: chart_cell = .rectangular
    public var measure: Measure = .count
    public var edge: chart_edge = chart_edge()
    public var sizing: Float = 0
}

@MemberwiseInit(.public) public struct BinLayer: ChartLayer {
    public var across: ChartColumn
    public var up: ChartColumn
    public var colors: ColorScale
    public var cells: ChartCells = ChartCells()
}

struct BinnedRows {
    let lattice: chart_lattice
    let bins: any MTLBuffer
    let picture: any MTLTexture
    let tints: (any MTLTexture)?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartCells: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { unsafe edge.refusals + chart_scaled.refusals(of: sizing, at: \.sizing) } }

extension BinLayer {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { colors.refusals + cells.refusals }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        switch page.isNumbered {
        case true: return []
        case false:
            let binned = try cells.binned(across: across, up: up, over: cells.lattice(on: page.geometry), measuredIn: page.frame, in: page.context, graph: &graph)
            return try binned.map { binned throws(RenderingError) in try page.colored(binned, as: cells, on: colors, graph: &graph) } ?? []
        }
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? { try await cells.hit(by: pointer, across: across, up: up) }
}

extension ChartPage {
    func colored(_ binned: BinnedRows, as cells: ChartCells, on colors: ColorScale, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        try scaled(binned.picture, over: binned.lattice, colors: colors, tinted: binned.tints, edge: cells.edge, sizing: cells.sizing, in: .x, covering: .y, graph: &graph)
    }
}

extension ChartCells {
    func lattice(on geometry: chart_frame) -> chart_lattice { chart_lattice(over: geometry, size: Float(max(size, 1)), cell: shape) }

    func binned(
        across: ChartColumn, up: ChartColumn, over lattice: chart_lattice, giving crowding: chart_crowding = chart_crowding(), measuredIn frame: ChartFrame, in context: EffectContext,
        graph: inout PassGraph
    ) throws(RenderingError) -> BinnedRows? {
        let (value, statistic): (ChartColumn, chart_statistic) =
            switch measure {
            case .count, .categories: (.number(1), .count)
            case .value(let column, let statistic): (column, statistic)
            }
        let (category, inks): (ChartColumn, [SIMD4<Float>]) =
            switch measure {
            case .count, .value: (.number(0), [])
            case .categories(let column, let colors): (column, colors.map { color in color.sRGB(in: context) })
            }
        let columns = [across.counted(along: up, value, category), up.counted(along: across, value, category), value, category]
        let rows = columns.compactMap(\.count).min() ?? 0
        let (width, height) = (Int(lattice.columns), Int(lattice.rows))
        func plane(_ format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
            return try graph.texture(descriptor, label: "Chart.Cells")
        }
        try RenderingError.require(max(width, height) <= Int(UInt16.max), .capacity(max(width, height), limit: Int(UInt16.max)))
        let binning = chart_binning(
            lattice: lattice, across: columns[0].measured(from: frame.across.origin), up: columns[1].measured(from: frame.up.origin), value: value.measured(from: 0),
            category: category.measured(from: 0), categories: UInt32(clamping: inks.count), statistic: statistic)
        switch rows {
        case 0: return nil
        default:
            let binned = BinnedRows(
                lattice: lattice, bins: try graph.buffer(of: UInt8.self, count: binning.size, label: "Chart.Bins"), picture: try plane(.rgba32Float),
                tints: try inks.isEmpty ? nil : plane(.rgba16Float))
            let knots = inks.enumerated().map { index, color in field_knot(at: Float(index), value: color) }
            let writing: [chart_bins_role: Pass.Plan.Resource?] = [.bins: .buffer(binned.bins), .picture: .texture(binned.picture), .tints: binned.tints.map { tints in .texture(tints) }]
            try graph.encode(
                Pass.Plan(size: SIMD2(width, height), writing: writing.compactMapValues(\.self), library: .bundle(EffectLibrary.bundle), reaching: columns.flatMap(\.buffers)) {
                    request, storage, size, refusal in
                    unsafe knots.withUnsafeBufferPointer { knots in
                        let drawing = unsafe chart_bins_drawing(
                            binning: binning, crowding: crowding.held, rows: UInt32(rows), colors: field_response(of: Array(knots), blend: .linear), knots: knots.baseAddress, knot_count: knots.count)
                        return unsafe withUnsafePointer(to: drawing) { drawing in unsafe chart_bins_plan(drawing, request, storage, size, refusal) }
                    }
                })
            return binned
        }
    }

    func hit(by pointer: ChartPointer, across: ChartColumn, up: ChartColumn) async throws(RenderingError) -> ChartHit? {
        let frame = pointer.frame
        let lattice = lattice(on: frame.record(in: pointer.area)).seen
        switch lattice.cell(at: pointer.values, in: frame) {
        case let cell?:
            let told = try await pointer.texel(at: cell) { _, graph throws(RenderingError) in try binned(across: across, up: up, over: lattice, measuredIn: frame, in: .idle, graph: &graph)?.picture }
            return told.flatMap { told in told.y > 0 ? lattice.hit(in: cell, rows: Int(told.z), value: told.x.isNaN ? nil : Double(told.x), on: frame) : nil }
        case nil: return nil
        }
    }
}

// --- [CELLS] ---------------------------------------------------------------------------

extension chart_lattice {
    func cell(at values: SIMD2<Double>, in frame: ChartFrame) -> SIMD2<UInt32>? {
        let index = index(across: Float(values.x - frame.across.origin), up: Float(values.y - frame.up.origin))
        return index == .max ? nil : SIMD2(index % columns, index / columns)
    }

    func hit(in cell: SIMD2<UInt32>, rows count: Int, value: Double?, on frame: ChartFrame) -> ChartHit {
        func interval(_ scale: value_scale, of place: Double, in count: UInt32, from origin: Double) -> ClosedRange<Double> {
            let (one, other) = (Double(scale.value(at: Float(place / Double(count)))) + origin, Double(scale.value(at: Float((place + 1) / Double(count)))) + origin)
            return min(one, other)...max(one, other)
        }
        let shift = self.cell == .hexagonal && cell.y % 2 == 1 ? 0.5 : 0
        return ChartHit(
            row: Int(cell.y * columns + cell.x), rows: count, across: interval(across, of: Double(cell.x) + shift, in: columns, from: frame.across.origin),
            up: interval(up, of: Double(cell.y), in: rows, from: frame.up.origin), value: value)
    }
}
