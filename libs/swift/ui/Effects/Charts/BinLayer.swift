public import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BinLayer: ChartLayer {
    public enum Measure: Equatable, Sendable {
        case count
        case value(ChartColumn, chart_statistic)
        case categories(ChartColumn, colors: [SIMD4<Float>])
    }

    public var across: ChartColumn
    public var up: ChartColumn
    public var measure: Measure = .count
    public var colors: ColorScale
    public var size: Double = 12
    public var cell: chart_cell = .rectangular
    public var crowding: chart_crowding = chart_crowding()
    public var edge: chart_edge = chart_edge()
    public var sizing: Float = 0
}

extension chart_crowding: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

struct ChartBins {
    let passes: [Pass]
    let bins: Pass.Argument
    let binning: chart_binning
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BinLayer {
    private func lattice(over geometry: chart_frame) -> chart_lattice { chart_lattice(over: geometry, size: Float(max(size, 1)), cell: cell) }

    public func row(at values: SIMD2<Double>, on page: ChartPage) -> Int? { lattice(over: page.geometry).row(at: SIMD2(values.x - page.frame.across.origin, values.y - page.frame.up.origin)) }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] { page.isPicked ? [] : try drawn(on: page, graph: &graph) }

    private func drawn(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let lattice = lattice(over: page.geometry)
        let (value, statistic): (ChartColumn, chart_statistic) =
            switch measure {
            case .count, .categories: (.number(1), .count)
            case .value(let column, let statistic): (column, statistic)
            }
        let (category, inks): (ChartColumn, [SIMD4<Float>]) =
            switch measure {
            case .count, .value: (.number(0), [])
            case .categories(let column, let colors): (column, colors)
            }
        let binned = try page.bins(across: across, up: up, value: value, category: category, categories: inks.count, statistic: statistic, over: lattice)
        let grid = Pass.Grid.threads(MTLSize(width: Int(lattice.columns), height: Int(lattice.rows), depth: 1))
        let numbers = try graph.plane(.rgba32Float, width: Int(lattice.columns), height: Int(lattice.rows), label: "Chart.Cells")
        let tints = try inks.isEmpty ? nil : graph.plane(.rgba16Float, width: Int(lattice.columns), height: Int(lattice.rows), label: "Chart.Tints")
        let measured = EffectLibrary.pass("chart_bins_measured", textures: [numbers], buffers: [binned.bins, .value(binned.binning), .value(crowding)], grid: grid)
        let mixed = tints.map { tints in
            let knots = inks.enumerated().map { index, color in field_knot(at: Float(index), value: color) }
            let answer = unsafe field_response(knots: field_knot_rows(first: nil, count: UInt32(knots.count), offset: 0), blend: .linear, measure: .value)
            return unsafe EffectLibrary.pass(
                "chart_bins_mixed", textures: [tints], buffers: [binned.bins, .value(binned.binning), .value(answer, accesses: []), .array(knots, accesses: [])], grid: grid)
        }
        let colored = try page.scaled(numbers, over: lattice, colors: colors, tinted: tints, edge: edge, sizing: sizing, in: .x, covering: .y, graph: &graph)
        return binned.passes + [measured] + [mixed].compactMap(\.self) + colored
    }
}

extension chart_lattice {
    func row(at values: SIMD2<Double>) -> Int? {
        let index = index(across: Float(values.x), up: Float(values.y))
        return index == .max ? nil : Int(index)
    }
}

extension ChartPage {
    func bins(
        across: ChartColumn, up: ChartColumn, value: ChartColumn = .number(1), category: ChartColumn = .number(0), categories: Int = 0, statistic: chart_statistic = .count, over lattice: chart_lattice
    ) throws(RenderingError) -> ChartBins {
        let columns = [across, up, value, category]
        let rows = columns.compactMap(\.count).min() ?? 0
        let (most, side) = (Int(chart_most_categories), Int(UInt16.max))
        try RenderingError.require(categories <= most, .capacity(categories, limit: most))
        try RenderingError.require(1...side ~= Int(lattice.columns) && 1...side ~= Int(lattice.rows), .parameters)
        let binning = chart_binning(
            lattice: lattice, across: across.measured(from: frame.across.origin), up: up.measured(from: frame.up.origin), value: value.measured(from: 0), category: category.measured(from: 0),
            categories: UInt32(categories), statistic: statistic)
        let bins = Pass.Transient(bytes: binning.size, label: "Chart.Bins")
        let read = columns.flatMap(\.buffers).map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)) }
        let added = EffectLibrary.pass("chart_bins_add", buffers: [.transient(bins), .value(binning, accesses: read)], grid: .threads(MTLSize(width: rows, height: 1, depth: 1)))
        return ChartBins(passes: [.fill(bins, value: 0)] + (rows == 0 ? [] : [added]), bins: .transient(bins), binning: binning)
    }
}

extension PassGraph {
    fileprivate mutating func plane(_ format: MTLPixelFormat, width: Int, height: Int, label: String) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
        return try texture(descriptor, label: label)
    }
}
