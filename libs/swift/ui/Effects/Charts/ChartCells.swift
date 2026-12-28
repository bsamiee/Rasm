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
    public var colors: ColorScale? = nil
}

struct BinnedRows {
    let lattice: chart_lattice
    let bins: any MTLBuffer
    let beneath: [Pass]
}

private struct Tally: Sendable {
    var count = 0
    var sum = 0.0
    var least = Double.infinity
    var most = -Double.infinity

    static func joined(_ one: Self, _ other: Self) -> Self {
        Self(count: one.count + other.count, sum: one.sum + other.sum, least: min(one.least, other.least), most: max(one.most, other.most))
    }

    func value(of statistic: chart_statistic) -> Double {
        switch statistic {
        case .count: Double(count)
        case .sum: sum
        case .mean: sum / Double(count)
        case .least: least
        case .most: most
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartCells: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { unsafe edge.refusals + chart_scaled.refusals(of: sizing, at: \.sizing) + colors.refusals } }

extension ChartCells {
    private var told: (value: ChartColumn, statistic: chart_statistic, category: ChartChannel) {
        switch measure {
        case .count: (.number(1), .count, .number(0))
        case .value(let column, let statistic): (column, statistic, .number(0))
        case .categories(let column, let colors): (.number(1), .count, .colors(column, of: colors))
        }
    }

    func lattice(on geometry: chart_frame) -> chart_lattice { chart_lattice(over: geometry, size: Float(max(size, 1)), cell: shape) }

    func binned(_ rows: ChartRows, giving crowding: chart_crowding, on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> BinnedRows? {
        let (lattice, told) = (lattice(on: page.geometry), told)
        let (width, height) = (Int(lattice.columns), Int(lattice.rows))
        let table = page.table(of: [rows.joined(by: told.value, told.category.column)], beside: [told.category])
        let binning = chart_binning(
            rows: table.rows[0], value: told.value.measured(), category: table.channels[0], lattice: lattice, crowding: crowding, statistic: told.statistic
        ).held
        try RenderingError.require(max(width, height) <= Int(UInt16.max), .capacity(max(width, height), limit: Int(UInt16.max)))
        switch binning.rows.count {
        case 0: return nil
        default:
            let bins = try graph.buffer(of: UInt8.self, count: binning.size, label: "Chart.Bins")
            func plane(_ format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
                try graph.effectTexture(like: page.target, size: SIMD2(width, height), format: format, label: "Chart.Cells")
            }
            let picture = try colors == nil ? nil : plane(.rgba32Float)
            let tints = try colors == nil || binning.category.knots == 0 ? nil : plane(.rgba16Float)
            let writing: [chart_bins_role: Pass.Plan.Resource?] = [.bins: .buffer(bins), .picture: picture.map { picture in .texture(picture) }, .tints: tints.map { tints in .texture(tints) }]
            try graph.encode(
                Pass.Plan(
                    unsafe chart_bins_plan, binning, size: SIMD2(width, height), reading: [.knots: table.knots], writing: writing.compactMapValues(\.self), library: .bundle(EffectLibrary.bundle),
                    reaching: table.buffers + told.value.buffers))
            let beneath =
                switch (picture, colors) {
                case (let picture?, let colors?): try page.scaled(picture, over: lattice, colors: colors, tinted: tints, edge: edge, sizing: sizing, graph: &graph)
                default: [Pass]()
                }
            return BinnedRows(lattice: lattice, bins: bins, beneath: beneath)
        }
    }

    func hit(_ rows: ChartRows, by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let (seen, told, frame) = (lattice(on: pointer.geometry).seen, told, pointer.frame)
        let rows = rows.joined(by: told.value, told.category.column)
        switch seen.cell(at: pointer.values, in: frame) {
        case let cell?:
            let (place, number, index) = (try await rows.reader(on: pointer.renderer), try await told.value.reader(on: pointer.renderer), cell.y * seen.columns + cell.x)
            let parts = try await pointer.folded(over: 0..<(rows.count ?? 0), from: Tally()) { tally, row in
                switch (place(row), number(row)) {
                case (let place?, let value?) where seen.index(of: place.low, in: frame) == index: Tally.joined(tally, Tally(count: 1, sum: value, least: value, most: value))
                default: tally
                }
            }
            let whole = parts.reduce(Tally(), Tally.joined)
            return whole.count > 0 ? seen.hit(in: cell, rows: whole.count, value: whole.value(of: told.statistic), on: frame) : nil
        case nil: return nil
        }
    }
}

// --- [CELLS] ---------------------------------------------------------------------------

extension chart_lattice {
    fileprivate func index(of values: SIMD2<Double>, in frame: ChartFrame) -> UInt32 {
        let measured = SIMD2<Float>(values - frame.origin)
        return index(across: measured.x, up: measured.y)
    }

    func cell(at values: SIMD2<Double>, in frame: ChartFrame) -> SIMD2<UInt32>? {
        let index = index(of: values, in: frame)
        return index == .max ? nil : SIMD2(index % columns, index / columns)
    }

    func hit(in cell: SIMD2<UInt32>, rows count: Int, value: Double?, on frame: ChartFrame) -> ChartHit {
        func interval(_ scale: shading_value_scale, of place: Double, in count: UInt32, from origin: Double) -> ClosedRange<Double> {
            let (one, other) = (Double(scale.value(at: Float(place / Double(count)))) + origin, Double(scale.value(at: Float((place + 1) / Double(count)))) + origin)
            return min(one, other)...max(one, other)
        }
        let shift = self.cell == .hexagonal && cell.y % 2 == 1 ? 0.5 : 0
        return ChartHit(
            row: Int(cell.y * columns + cell.x), rows: count, across: interval(across, of: Double(cell.x) + shift, in: columns, from: frame.across.origin),
            up: interval(up, of: Double(cell.y), in: rows, from: frame.up.origin), value: value)
    }
}
