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

extension ChartCells: Ranged {
    public func refusals(in _: Void) -> [RenderingError.Refusal] {
        let invalid: [RenderingError.Refusal] = Float(size).isNormal && size > 0 ? [] : [.init(.invalid, value: size, stating: "A cell needs a positive finite size")]
        return unsafe invalid + edge.refusals + chart_scaled.refusals(of: sizing, at: \.sizing) + colors.refusals
    }
}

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

    func binned(
        _ rows: ChartRows, giving crowding: chart_crowding, on page: ChartPage, graph: inout PassGraph
    ) throws(RenderingError) -> (lattice: chart_lattice, bins: any MTLBuffer, beneath: [Pass])? {
        let binning = try binning(rows, giving: crowding, on: page.frame, over: page.geometry, in: page.context)
        return try binning.map { binning throws(RenderingError) -> (lattice: chart_lattice, bins: any MTLBuffer, beneath: [Pass]) in
            let bins = try graph.buffer(of: UInt8.self, count: binning.record.size, label: "Chart.Bins")
            return (binning.record.lattice, bins, try draw(binning, into: bins, on: page, graph: &graph))
        }
    }

    private func draw(_ binning: Binning, into bins: any MTLBuffer, on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        func plane(_ format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture { try graph.effectTexture(like: page.target, size: binning.size, format: format, label: "Chart.Cells") }
        switch colors {
        case nil:
            try graph.encode(binning.plan(writing: [.bins: .buffer(bins)]))
            return []
        case let colors?:
            let values = try plane(.rgba32Float)
            let tints = try binning.record.category.knots == 0 ? nil : plane(.rgba16Float)
            let outputs: [chart_bins_role: Pass.Plan.Resource?] = [.bins: .buffer(bins), .picture: .texture(values), .tints: tints.map { .texture($0) }]
            try graph.encode(binning.plan(writing: outputs.compactMapValues(\.self)))
            return try page.scaled(values, over: binning.record.lattice, colors: colors, tinted: tints, edge: edge, sizing: sizing, graph: &graph)
        }
    }

    func counted(_ rows: ChartRows, giving crowding: chart_crowding, by pointer: ChartPointer) async throws(RenderingError) -> (hit: ChartHit?, givesWay: (@Sendable (SIMD2<Float>) -> Bool)?)? {
        switch try binning(rows, giving: crowding, on: pointer.frame, over: pointer.geometry, in: pointer.context) {
        case nil: return nil
        case let binning?:
            let (lattice, crowding) = (binning.record.lattice, binning.record.crowding)
            let (seen, count) = (lattice.seen, binning.size.x * binning.size.y)
            let bins: any MTLBuffer
            let hit: ChartHit?
            switch (colors, seen.cell(under: pointer)) {
            case (.some, let cell?):
                bins = try pointer.renderer.device.buffer(of: UInt8.self, count: binning.record.size, options: .storageModeShared, label: "Chart.Bins")
                let ink = try await pointer.pick { page, graph throws(RenderingError) in try draw(binning, into: bins, on: page, graph: &graph) }
                hit = try ink.flatMap { _ throws(RenderingError) -> ChartHit? in
                    let total = try unsafe bins.withRows(of: chart_bin.self, count: count) { bins in binning.total(in: cell, from: bins) }
                    return total.rows > 0 ? seen.hit(in: cell, rows: total.rows, value: total.value, on: pointer.frame) : nil
                }
            case _ where crowding.handover.y > 0:
                bins = try await pointer.filled(binning.record.size, of: UInt8.self) { bins, graph throws(RenderingError) in try graph.encode(binning.plan(writing: [.bins: .buffer(bins)])) }
                hit = nil
            default: return nil
            }
            @Sendable func givesWay(_ place: SIMD2<Float>) -> Bool {
                withExtendedLifetime(bins) {
                    let rows = unsafe lattice.rows(in: bins.contents().assumingMemoryBound(to: chart_bin.self), count: count, across: place.x, up: place.y)
                    return crowding.share(ofRows: rows) >= 1
                }
            }
            return (hit, crowding.handover.y > 0 ? givesWay : nil)
        }
    }

    private func binning(_ rows: ChartRows, giving crowding: chart_crowding, on frame: ChartFrame, over geometry: chart_frame, in context: EffectContext) throws(RenderingError) -> Binning? {
        let (value, statistic, category): (ChartColumn, chart_statistic, ChartChannel) =
            switch measure {
            case .count: (.number(1), .count, .number(0))
            case .value(let column, let statistic): (column, statistic, .number(0))
            case .categories(let column, let colors): (column, .count, .colors(column, of: colors))
            }
        try RenderingError.require(size > 0 && Float(size).isNormal, .parameters)
        let (joined, lattice) = (rows.joined(by: value, category.column), lattice(on: geometry))
        let (told, longest) = (value.sliced(to: joined.range), Int(max(lattice.columns, lattice.rows)))
        let table = try frame.table(of: [joined], beside: [category.sliced(to: joined.range)], in: context)
        let isRead = colors != nil || crowding.handover.y > 0 || crowding.thinning > 0
        try RenderingError.require(min(lattice.columns, lattice.rows) > 0, .parameters)
        try RenderingError.require(count: longest, within: 1...Int(UInt16.max), at: "cells.size", of: "cells along one side")
        let record = chart_binning(rows: table.rows[0], value: told.measured(), category: table.channels[0], lattice: lattice, crowding: crowding, statistic: statistic).held
        return isRead && !table.isEmpty ? Binning(record: record, table: table, measured: told.buffers) : nil
    }
}

private struct Binning {
    let record: chart_binning
    let table: ChartTable
    let measured: [any MTLBuffer]

    var size: SIMD2<Int> { SIMD2(Int(record.lattice.columns), Int(record.lattice.rows)) }

    func plan(writing outputs: [chart_bins_role: Pass.Plan.Resource]) -> Pass.Plan {
        Pass.Plan(unsafe chart_bins_plan, record, size: size, reading: [.knots: table.knots], writing: outputs, library: EffectLibrary.planLibrary, reaching: table.buffers + measured)
    }

    func total(in cell: SIMD2<UInt32>, from bins: Span<chart_bin>) -> (rows: Int, value: Double) {
        let lattice = record.lattice
        func physical(_ cell: UInt32, _ merged: Float, _ count: UInt32) -> Range<UInt32> {
            let width: UInt32 = merged >= 0.5 ? 2 : 1
            return cell * width..<min((cell + 1) * width, count)
        }
        let across = physical(cell.x, lattice.merged.x, lattice.columns)
        let up = physical(cell.y, lattice.merged.y, lattice.rows)
        let held = product(up, across).compactMap { row, column -> chart_bin? in
            let bin = bins[Int(row * lattice.columns + column)]
            return bin.count > 0 ? bin : nil
        }
        let (count, sum) = (held.reduce(0) { count, bin in count + Int(bin.count) }, held.reduce(0) { sum, bin in sum + Double(bin.sum) })
        let value =
            switch record.statistic {
            case .count: Double(count)
            case .sum: sum
            case .mean: sum / Double(max(1, count))
            case .least: held.map { bin in Double(float_of(~bin.least)) }.min() ?? .nan
            case .most: held.map { bin in Double(float_of(bin.most)) }.max() ?? .nan
            }
        return (count, value)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension chart_lattice {
    func cell(under pointer: ChartPointer) -> SIMD2<UInt32>? {
        let frame = pointer.geometry
        let shares = frame.shares(right: Float(pointer.place.x), down: Float(pointer.place.y))
        let x = Float(columns) * shading_value_scale_share_from(across, frame.across, shares.x)
        let y = Float(rows) * shading_value_scale_share_from(up, frame.up, shares.y)
        let at = cell(across: x, up: y)
        return shares.x.isFinite && shares.y.isFinite && (0..<Float(columns)).contains(at.x) && (0..<Float(rows)).contains(at.y) ? SIMD2(UInt32(at.x), UInt32(at.y)) : nil
    }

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
