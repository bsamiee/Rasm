public import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MarkLayer: ChartLayer {
    @MemberwiseInit(.public) public struct Crowding: Equatable, Sendable {
        @Init(label: "_") public var record: chart_crowding
        public var size: Double = 12
        public var cell: chart_cell = .rectangular
    }

    @MemberwiseInit(.public) public struct Rows: Equatable, Sendable {
        public var across: ChartColumn
        public var up: ChartColumn
        public var shape: ChartColumn = .number(0)
        public var radius: ChartChannel = .number(3)
        public var turn: ChartChannel = .number(0)
        public var color: ChartChannel = .color(SIMD4(0, 0, 0, 1))
        public var opacity: ChartChannel = .number(1)
    }

    @Init(label: "_") public var rows: Rows
    public var earlier: Rows? = nil
    public var progress: Float = 1
    public var shapes: [chart_shape] = [.disk]
    public var crowding: Crowding? = nil
    public var outline: SIMD4<Float> = .zero
    public var outlineWidth: Float = 0
}

@MemberwiseInit(.public) public struct BarLayer: ChartLayer {
    @MemberwiseInit(.public) public struct Rows: Equatable, Sendable {
        public var across: (low: ChartColumn, high: ChartColumn)
        public var up: (low: ChartColumn, high: ChartColumn)
        public var color: ChartChannel = .color(SIMD4(0, 0, 0, 1))
        public var opacity: ChartChannel = .number(1)

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.across == rhs.across && lhs.up == rhs.up && lhs.color == rhs.color && lhs.opacity == rhs.opacity }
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
    public var outline: SIMD4<Float> = .zero
    public var outlineWidth: Float = 0
}

extension chart_shape: Equatable {
    public static let disk = polygon(0)
    public static let square = polygon(4, turn: .pi / 4)
    public static let diamond = polygon(4)
    public static let triangle = polygon(3)
    public static let plus = Self(corners: 0, inset: 0, roundness: 0, arm: 0.3, aspect: 1, turn: 0)
    public static let cross = Self(corners: 0, inset: 0, roundness: 0, arm: 0.3, aspect: 1, turn: .pi / 4)

    public static func polygon(_ corners: Int, inset: Float = 0, roundness: Float = 0, turn: Float = 0) -> Self {
        Self(corners: Float(corners), inset: inset, roundness: roundness, arm: 0, aspect: 1, turn: turn)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) }
}

extension chart_edge: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension chart_cushion: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

// --- [MARKS] ---------------------------------------------------------------------------

extension MarkLayer.Rows {
    fileprivate var channels: [ChartChannel] { [radius, turn, color, opacity] }

    fileprivate var buffers: [any MTLBuffer] { [across, up, shape].flatMap(\.buffers) }

    fileprivate var count: Int { ([across, up, shape] + channels.map(\.column)).compactMap(\.count).min() ?? 0 }

    fileprivate func record(_ channels: ArraySlice<chart_channel>, on frame: ChartFrame) -> chart_mark_columns {
        let first = channels.startIndex
        return unsafe chart_mark_columns(
            across: across.measured(from: frame.across.origin), up: up.measured(from: frame.up.origin), shape: shape.measured(from: 0), radius: channels[first], turn: channels[first + 1],
            color: channels[first + 2], opacity: channels[first + 3])
    }
}

extension MarkLayer {
    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let states = [rows, earlier ?? rows]
        let (channels, answers) = try page.channels(states.flatMap(\.channels), graph: graph)
        let count = states.map(\.count).max() ?? 0
        let lattice = crowding.map { crowding in chart_lattice(over: page.geometry, size: Float(max(crowding.size, 1)), cell: crowding.cell) }
        let binned = try lattice.map { lattice throws(RenderingError) in try page.bins(across: rows.across, up: rows.up, over: lattice) }
        let record = unsafe chart_marks(
            frame: page.geometry, page: page.record, rows: rows.record(channels.prefix(4), on: page.frame), earlier: states[1].record(channels.suffix(4), on: page.frame),
            lattice: lattice ?? chart_lattice(), crowding: crowding?.record ?? chart_crowding(), outline: outline, outline_width: outlineWidth,
            progress: earlier == nil ? 1 : held(progress, in: 0...1), shapes: UInt32(max(shapes.count, 1)))
        let read = (answers + states.flatMap(\.buffers)).map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .vertex)) }
        let bindings: [Pass.Binding: Pass.Argument] = unsafe [.buffer(0): .value(record, accesses: read), .buffer(1): .array(shapes.isEmpty ? [.disk] : shapes)].merging(
            binned.map { binned in [.buffer(2): binned.bins] } ?? [:]
        ) { stated, _ in stated }
        let constants: FunctionConstants = [Int(chart_constant_crowded.rawValue): .bool(binned != nil)]
        let drawn = page.pass("chart_marks_vertex", "chart_marks_fragment", instances: count, bindings: bindings, constants: constants, label: "Chart.Marks")
        return count == 0 ? [] : (binned?.passes ?? []) + [drawn]
    }
}

// --- [BARS] ----------------------------------------------------------------------------

extension BarLayer.Rows {
    fileprivate var channels: [ChartChannel] { [color, opacity] }

    fileprivate var columns: [ChartColumn] { [across.low, across.high, up.low, up.high] }

    fileprivate var count: Int { (columns + channels.map(\.column)).compactMap(\.count).min() ?? 0 }

    fileprivate func record(_ channels: ArraySlice<chart_channel>, on frame: ChartFrame) -> chart_bar_columns {
        unsafe chart_bar_columns(
            across_low: across.low.measured(from: frame.across.origin), across_high: across.high.measured(from: frame.across.origin), up_low: up.low.measured(from: frame.up.origin),
            up_high: up.high.measured(from: frame.up.origin), color: channels[channels.startIndex], opacity: channels[channels.startIndex + 1])
    }
}

extension BarLayer {
    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let states = [rows, earlier ?? rows]
        let (channels, answers) = try page.channels(states.flatMap(\.channels), graph: graph)
        let count = states.map(\.count).max() ?? 0
        try RenderingError.require(cushions.map { cushions in cushions.rows.count >= count } ?? true, .parameters)
        let raised = try cushions.map { cushions throws(RenderingError) in
            let rows = cushions.rows.map { row in SIMD4(row.slope.x, row.slope.y, row.curvature.x, row.curvature.y) }
            return try page.session.resources(of: Self.self, for: rows, in: graph) { allocator throws(RenderingError) in
                try allocator.buffer(copying: (rows.isEmpty ? [.zero] : rows).span, label: "Chart.Cushions")
            }
        }
        let record = unsafe chart_bars(
            frame: page.geometry, page: page.record, rows: rows.record(channels.prefix(2), on: page.frame), earlier: states[1].record(channels.suffix(2), on: page.frame),
            cushions: raised?.gpuAddress ?? 0, edge: edge, light: packed_float3(simd_normalize(cushions?.light ?? SIMD3(0, 0, 1))), ambient: cushions?.ambient ?? 1, outline: outline,
            outline_width: outlineWidth, progress: earlier == nil ? 1 : held(progress, in: 0...1), follow: follow, reserved: 0)
        let read = (answers + states.flatMap(\.columns).flatMap(\.buffers) + [raised].compactMap(\.self)).map { buffer in
            PassResourceUsage(resource: buffer, access: .read(stages: [.vertex, .fragment]))
        }
        let bindings: [Pass.Binding: Pass.Argument] = unsafe [.buffer(0): .value(record, accesses: read)]
        return count == 0 ? [] : [page.pass("chart_bars_vertex", "chart_bars_fragment", instances: count, bindings: bindings, label: "Chart.Bars")]
    }
}
