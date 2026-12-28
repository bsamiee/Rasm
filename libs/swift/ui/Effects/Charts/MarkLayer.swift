public import ChartsLayout
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MarkLayer: ChartLayer {
    @MemberwiseInit(.public) public struct Crowding: Equatable, Sendable {
        @Init(label: "_") public var record: chart_crowding
        public var cells: ChartCells = ChartCells()
        public var colors: ColorScale? = nil
    }

    @MemberwiseInit(.public) public struct Rows: Equatable, Sendable {
        public var across: ChartColumn
        public var up: ChartColumn
        public var shape: ChartColumn = .number(0)
        public var radius: ChartChannel = .number(3)
        public var turn: ChartChannel = .number(0)
        public var color: ChartChannel = .color(.theme(\.primaryInk))
        public var opacity: ChartChannel = .number(1)
        public var count: Int? = nil
    }

    @Init(label: "_") public var rows: Rows
    public var earlier: Rows? = nil
    public var progress: Float = 1
    public var shapes: [chart_shape] = [.disk]
    public var crowding: Crowding? = nil
    public var outline: EffectColor = .light(.zero)
    public var outlineWidth: Float = 0
}

@MemberwiseInit(.public) public struct BarLayer: ChartLayer {
    @MemberwiseInit(.public) public struct Rows: Equatable, Sendable {
        public var across: (low: ChartColumn, high: ChartColumn)
        public var up: (low: ChartColumn, high: ChartColumn)
        public var color: ChartChannel = .color(.theme(\.primaryInk))
        public var opacity: ChartChannel = .number(1)
        public var count: Int? = nil

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.across == rhs.across && lhs.up == rhs.up && lhs.color == rhs.color && lhs.opacity == rhs.opacity && lhs.count == rhs.count }
    }

    @MemberwiseInit(.public) public struct Cushions: Equatable, Sendable {
        @Init(label: "_") public var rows: [chart_cushion]
        public var light: SIMD3<Float> = SIMD3(0.09, 0.19, 0.98)
        public var ambient: Float = 0.3
    }

    @Init(label: "_") public var rows: Rows
    public var earlier: Rows? = nil
    public var progress: Float = 1
    public var follow: chart_follow = .row
    public var cushions: Cushions? = nil
    public var edge: chart_edge = chart_edge()
    public var glow: chart_glow = chart_glow()
    public var outline: EffectColor = .light(.zero)
    public var outlineWidth: Float = 0
}

extension chart_shape {
    public static let disk = polygon(0)
    public static let square = polygon(4, turn: .degrees(45))
    public static let diamond = polygon(4)
    public static let triangle = polygon(3)
    public static let plus = Self(corners: 0, inset: 0, roundness: 0, arm: 0.3, aspect: 1, turn: 0)
    public static let cross = Self(corners: 0, inset: 0, roundness: 0, arm: 0.3, aspect: 1, turn: .pi / 4)

    public static func polygon(_ corners: Int, inset: Float = 0, roundness: Float = 0, turn: Angle = .zero) -> Self {
        Self(corners: Float(corners), inset: inset, roundness: roundness, arm: 0, aspect: 1, turn: Float(turn.radians))
    }
}

// --- [MARKS] ---------------------------------------------------------------------------

extension [ChartColumn] {
    fileprivate func rows(upTo count: Int?) -> Int {
        let stated: [Int?] = map(\.count) + [count]
        return stated.compactMap(\.self).min() ?? 1
    }
}

extension MarkLayer.Rows {
    fileprivate var channels: [ChartChannel] { [radius, turn, color, opacity] }

    fileprivate var columns: [ChartColumn] { [across.counted(along: up), up.counted(along: across), shape] }

    fileprivate var rows: Int { (columns + channels.map(\.column)).rows(upTo: count) }

    fileprivate func record(_ channels: ArraySlice<chart_channel>, on frame: ChartFrame) -> chart_mark_columns {
        let columns = columns
        let first = unsafe channels.startIndex
        return unsafe chart_mark_columns(
            across: columns[0].measured(from: frame.across.origin), up: columns[1].measured(from: frame.up.origin), shape: columns[2].measured(from: 0), radius: channels[first],
            turn: channels[first + 1], color: channels[first + 2], opacity: channels[first + 3])
    }
}

extension MarkLayer.Crowding: Ranged { public func refusals(in _: Void) -> [RenderingError.Refusal] { record.refusals + cells.refusals + colors.refusals } }

extension MarkLayer {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let states: [Rows] = [rows] + [earlier].compactMap(\.self)
        let numbers = unsafe chart_marks.refusals(of: outlineWidth, at: \.outline_width) + chart_marks.refusals(of: progress, at: \.progress)
        let parts: [[RenderingError.Refusal]] = [states.flatMap(\.channels).flatMap(\.scale.refusals), shapes.refusals, crowding.refusals, numbers]
        return Array(parts.joined())
    }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let states = [rows, earlier ?? rows]
        let count = states.map(\.rows).max() ?? 0
        return count == 0 ? [] : try drawn(states, count: count, on: page, graph: &graph)
    }

    private func drawn(_ states: [Rows], count: Int, on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let (channels, answers) = try unsafe page.channels(states.flatMap(\.channels), graph: graph)
        let binned = try crowding.flatMap { crowding throws(RenderingError) in
            try crowding.cells.binned(
                across: rows.across, up: rows.up, over: crowding.cells.lattice(on: page.geometry), giving: crowding.record, measuredIn: page.frame, in: page.context, graph: &graph)
        }
        let beneath: [Pass] =
            switch (binned, crowding?.cells, page.isNumbered ? nil : crowding?.colors) {
            case (let binned?, let cells?, let colors?): try page.colored(binned, as: cells, on: colors, graph: &graph)
            default: []
            }
        let figures: [chart_shape] = shapes.isEmpty ? [.disk] : shapes.map(\.held)
        let buffers: [any MTLBuffer] = answers + states.flatMap(\.columns).flatMap(\.buffers)
        let (lattice, crowds): (chart_lattice, chart_crowding) = (binned?.lattice ?? chart_lattice(), crowding?.record ?? chart_crowding())
        let shown: Float = earlier == nil ? 1 : progress
        nonisolated(unsafe) let record = unsafe chart_marks(
            frame: page.geometry, page: page.placement, rows: states[0].record(channels.prefix(4), on: page.frame), earlier: states[1].record(channels.suffix(4), on: page.frame),
            lattice: lattice, crowding: crowds, outline: outline.sRGB(in: page.context), outline_width: outlineWidth, progress: shown, shapes: UInt32(figures.count), count: UInt32(count)
        ).held
        let seen = try graph.buffer(of: SIMD4<UInt32>.self, count: count / 4 + 1, label: "Chart.MarksSeen")
        let corners = try graph.buffer(of: SIMD4<UInt32>.self, count: 1, label: "Chart.MarkCorners")
        let writing: [chart_marks_role: Pass.Plan.Resource] = [.rows: .buffer(seen), .counts: .buffer(corners)]
        try graph.encode(
            Pass.Plan(size: SIMD2(1, 1), reading: [.bins: binned.map { binned in .buffer(binned.bins) }], writing: writing, library: .bundle(EffectLibrary.bundle), reaching: buffers) {
                request, storage, size, refusal in
                figures.withUnsafeBufferPointer { shapes in
                    unsafe withUnsafePointer(to: chart_marks_drawing(marks: record, shapes: shapes.baseAddress)) { drawing in unsafe chart_marks_plan(drawing, request, storage, size, refusal) }
                }
            })
        let read = buffers.map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .vertex)) }
        let bindings: [Pass.Binding: Pass.Argument?] = unsafe [
            .buffer(0): .value(record, accesses: read), .buffer(1): .array(figures), .buffer(2): binned.map { binned in .buffer(binned.bins) }, .buffer(3): .buffer(seen)
        ]
        let marks = page.pass(
            "chart_marks_vertex", "chart_marks_fragment", .indirect(.triangleStrip, arguments: corners), bindings: bindings.compactMapValues(\.self),
            constants: [Int(chart_constant.crowded.rawValue): .bool(binned != nil)], label: "Chart.Marks")
        return beneath + [marks]
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        switch pointer.drawn {
        case let row?:
            let places = rows.columns
            return try await pointer.hit(row: row, of: (across: (places[0], places[0]), up: (places[1], places[1])), value: rows.color.column, turn: rows.turn.column)
        case nil:
            let shown = crowding.flatMap { crowding in crowding.colors.map { _ in crowding.cells } }
            return switch shown {
            case let cells?: try await cells.hit(by: pointer, across: rows.across, up: rows.up)
            case nil: nil
            }
        }
    }
}

// --- [BARS] ----------------------------------------------------------------------------

extension BarLayer.Rows {
    fileprivate var channels: [ChartChannel] { [color, opacity] }

    fileprivate var columns: [ChartColumn] {
        let stated = [across.low, across.high, up.low, up.high]
        let first = stated.map(\.firstRow).max() ?? 0
        return stated.map { column in column.counted(from: first) }
    }

    fileprivate var rows: Int { (columns + channels.map(\.column)).rows(upTo: count) }

    fileprivate func record(_ channels: ArraySlice<chart_channel>, on frame: ChartFrame) -> chart_bar_columns {
        let columns = columns
        return unsafe chart_bar_columns(
            across_low: columns[0].measured(from: frame.across.origin), across_high: columns[1].measured(from: frame.across.origin), up_low: columns[2].measured(from: frame.up.origin),
            up_high: columns[3].measured(from: frame.up.origin), color: channels[channels.startIndex], opacity: channels[channels.startIndex + 1])
    }
}

extension BarLayer {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let states: [Rows] = [rows] + [earlier].compactMap(\.self)
        let numbers = unsafe chart_bars.refusals(of: outlineWidth, at: \.outline_width) + chart_bars.refusals(of: progress, at: \.progress)
        let shaded = [cushions].compactMap(\.self).flatMap { cushions in unsafe chart_bars.refusals(of: cushions.ambient, at: \.ambient) }
        let parts: [[RenderingError.Refusal]] = [states.flatMap(\.channels).flatMap(\.scale.refusals), edge.refusals, glow.refusals, numbers, shaded]
        return Array(parts.joined())
    }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let states = [rows, earlier ?? rows]
        let (channels, answers) = try unsafe page.channels(states.flatMap(\.channels), graph: graph)
        let count = states.map(\.rows).max() ?? 0
        try RenderingError.require(cushions.map { cushions in cushions.rows.count >= count } ?? true, .parameters)
        let raised = try cushions.map { cushions throws(RenderingError) in
            let rows = cushions.rows.map { row in SIMD4(row.slope.x, row.slope.y, row.curvature.x, row.curvature.y) }
            return try page.session.resources(of: Self.self, for: rows, in: graph) { allocator throws(RenderingError) in try allocator.buffer(copying: rows.span, label: "Chart.Cushions") }
        }
        let (toward, ambient): (SIMD3<Float>, Float) = cushions.map { cushions in (simd_normalize(cushions.light), cushions.ambient) } ?? (SIMD3(0, 0, 1), 1)
        let (address, shown): (UInt64, Float) = (raised?.gpuAddress ?? 0, earlier == nil ? 1 : progress)
        let record = unsafe chart_bars(
            frame: page.geometry, page: page.placement, rows: rows.record(channels.prefix(2), on: page.frame), earlier: states[1].record(channels.suffix(2), on: page.frame),
            cushions: address, edge: edge, light: packed_float3(toward), ambient: ambient, outline: outline.sRGB(in: page.context), outline_width: outlineWidth, progress: shown, follow: follow,
            glow: glow
        ).held
        let reached: [any MTLBuffer] = answers + states.flatMap(\.columns).flatMap(\.buffers) + [raised].compactMap(\.self)
        let read = reached.map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: [.vertex, .fragment])) }
        let corners = Pass.Draw.primitives(.triangleStrip, vertexCount: 4, instances: count)
        return count == 0 ? [] : [page.pass("chart_bars_vertex", "chart_bars_fragment", corners, bindings: unsafe [.buffer(0): .value(record, accesses: read)], label: "Chart.Bars")]
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        let ends = rows.columns
        return switch pointer.drawn {
        case let row?: try await pointer.hit(row: row, of: (across: (ends[0], ends[1]), up: (ends[2], ends[3])), value: rows.color.column)
        case nil: nil
        }
    }
}
