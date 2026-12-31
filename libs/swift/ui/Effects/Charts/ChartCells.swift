internal import Algorithms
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

private struct Binning {
    let record: chart_binning
    let table: ChartTable
    let measured: [any MTLBuffer]

    var size: SIMD2<Int> { SIMD2(Int(record.lattice.columns), Int(record.lattice.rows)) }

    func plan(writing outputs: [chart_bins_role: Pass.Plan.Resource]) -> Pass.Plan {
        Pass.Plan(
            unsafe chart_bins_plan, record, size: size, reading: [.knots: table.knots], writing: outputs, library: EffectLibrary.planLibrary, reaching: table.buffers + measured)
    }
}

struct CountedCells: Sendable {
    fileprivate let record: chart_binning
    fileprivate let bins: any MTLBuffer
    fileprivate(set) var hit: ChartHit?

    func givesWay(to place: SIMD2<Float>) -> Bool {
        record.crowding.share(ofRows: unsafe record.lattice.rows(in: bins.contents().assumingMemoryBound(to: chart_bin.self), across: place.x, up: place.y)) >= 1
    }

    fileprivate func total(in cell: SIMD2<UInt32>, of seen: chart_lattice) -> (rows: Int, value: Double) {
        let (columns, wide, tall) = (record.lattice.columns, record.lattice.columns / seen.columns, record.lattice.rows / seen.rows)
        let rows = unsafe UnsafeBufferPointer(start: bins.contents().assumingMemoryBound(to: chart_bin.self), count: Int(columns * record.lattice.rows))
        let held = product(0..<tall, 0..<wide).map { up, across in unsafe rows[Int((cell.y * tall + up) * columns + cell.x * wide + across)] }.filter { bin in bin.count > 0 }
        let (count, sum) = (held.reduce(0) { count, bin in count + Int(bin.count) }, held.reduce(0) { sum, bin in sum + Double(bin.sum) })
        let value =
            switch record.statistic {
            case .count: Double(count)
            case .sum: sum
            case .mean: sum / Double(count)
            case .least: held.map { bin in Double(Float(rank: ~bin.least)) }.min() ?? .nan
            case .most: held.map { bin in Double(Float(rank: bin.most)) }.max() ?? .nan
            }
        return (count, value)
    }
}

extension ChartCells: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { unsafe edge.refusals + chart_scaled.refusals(of: sizing, at: \.sizing) + colors.refusals } }

extension ChartCells {
    var authoredColors: [EffectColor] {
        let categories: [EffectColor] =
            switch measure {
            case .count, .value: []
            case .categories(_, let colors): colors
            }
        return categories + (colors?.authoredColors ?? [])
    }

    func lattice(on geometry: chart_frame) -> chart_lattice { chart_lattice(over: geometry, size: Float(size), cell: shape) }

    private func binning(_ rows: ChartRows, giving crowding: chart_crowding, on frame: ChartFrame, over geometry: chart_frame, in context: EffectContext) throws(RenderingError) -> Binning? {
        let (value, statistic, category): (ChartColumn, chart_statistic, ChartChannel) =
            switch measure {
            case .count: (.number(1), .count, .number(0))
            case .value(let column, let statistic): (column, statistic, .number(0))
            case .categories(let column, let colors): (column, .count, .colors(column, of: colors))
            }
        let (joined, lattice) = (rows.joined(by: value, category.column), lattice(on: geometry))
        let (told, longest) = (value.sliced(to: joined.range), Int(max(lattice.columns, lattice.rows)))
        let table = try frame.table(of: [joined], beside: [category.sliced(to: joined.range)], in: context)
        let isRead = colors != nil || crowding.handover.y > 0 || crowding.thinning > 0
        try RenderingError.require(size > 0 && min(lattice.columns, lattice.rows) > 0, .parameters)
        try RenderingError.require(count: longest, within: 1...Int(UInt16.max), at: "cells.size", of: "cells along one side")
        let record = chart_binning(rows: table.rows[0], value: told.measured(), category: table.channels[0], lattice: lattice, crowding: crowding, statistic: statistic).held
        return isRead && !table.isEmpty ? Binning(record: record, table: table, measured: told.buffers) : nil
    }

    func binned(
        _ rows: ChartRows, giving crowding: chart_crowding, on page: ChartPage, graph: inout PassGraph
    ) throws(RenderingError) -> (lattice: chart_lattice, bins: any MTLBuffer, beneath: [Pass])? {
        let binning = try binning(rows, giving: crowding, on: page.frame, over: page.geometry, in: page.context)
        return try binning.map { binning throws(RenderingError) -> (lattice: chart_lattice, bins: any MTLBuffer, beneath: [Pass]) in
            func plane(_ format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture { try graph.effectTexture(like: page.target, size: binning.size, format: format, label: "Chart.Cells") }
            let bins = try graph.buffer(of: UInt8.self, count: binning.record.size, label: "Chart.Bins")
            let picture = try colors.map { colors throws(RenderingError) -> (values: any MTLTexture, tints: (any MTLTexture)?, colors: ColorScale) in
                (values: try plane(.rgba32Float), tints: try binning.record.category.knots == 0 ? nil : plane(.rgba16Float), colors: colors)
            }
            let writing: [chart_bins_role: Pass.Plan.Resource?] = [.bins: .buffer(bins), .picture: picture.map { .texture($0.values) }, .tints: picture?.tints.map { .texture($0) }]
            try graph.encode(binning.plan(writing: writing.compactMapValues(\.self)))
            let beneath = try picture.map { picture throws(RenderingError) -> [Pass] in
                try page.scaled(picture.values, over: binning.record.lattice, colors: picture.colors, tinted: picture.tints, edge: edge, sizing: sizing, graph: &graph)
            }
            return (binning.record.lattice, bins, beneath ?? [])
        }
    }

    func counted(_ rows: ChartRows, giving crowding: chart_crowding, by pointer: ChartPointer) async throws(RenderingError) -> CountedCells? {
        switch try binning(rows, giving: crowding, on: pointer.frame, over: pointer.geometry, in: pointer.context) {
        case let binning?:
            let bins = try await pointer.filled(binning.record.size, of: UInt8.self) { bins, graph throws(RenderingError) in try graph.encode(binning.plan(writing: [.bins: .buffer(bins)])) }
            let seen = binning.record.lattice.seen
            let isInked = try await colors == nil ? false : pointer.isInked { page, graph throws(RenderingError) in try binned(rows, giving: crowding, on: page, graph: &graph)?.beneath ?? [] }
            var counted = CountedCells(record: binning.record, bins: bins)
            counted.hit = (isInked ? seen.cell(at: pointer.values, in: pointer.frame) : nil).map { cell in
                let total = counted.total(in: cell, of: seen)
                return seen.hit(in: cell, rows: total.rows, value: total.value, on: pointer.frame)
            }
            return counted
        case nil: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension chart_lattice {
    func cell(at values: SIMD2<Double>, in frame: ChartFrame) -> SIMD2<UInt32>? {
        let measured = SIMD2<Float>(values - frame.origin)
        let index = index(across: measured.x, up: measured.y)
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

extension Float { fileprivate init(rank: UInt32) { self.init(bitPattern: rank >> 31 == 1 ? rank ^ 0x8000_0000 : 0 &- rank) } }
