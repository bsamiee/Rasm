public import ChartsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FlowField: Equatable, Sendable {
    @Init(label: "_") public var vectors: any MTLTexture
    public var across: ClosedRange<Double>
    public var up: ClosedRange<Double>
    public var direction: chart_direction = .vector

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.vectors === rhs.vectors && lhs.across == rhs.across && lhs.up == rhs.up && lhs.direction == rhs.direction }
}

@MemberwiseInit(.public) public struct StreakLayer: ChartLayer {
    @Init(label: "_") public var field: FlowField
    public var colors: ColorScale
    public var length: Double = 24
    public var grain: Double = 2
    public var steps: Int = 16
    public var contrast: Float = 1
    public var tones: ClosedRange<Float> = 0.5...1.5
    public var ripple: Float = 0.3
    public var phase: Float = 0
    public var seed: UInt32 = 0
}

@MemberwiseInit(.public) public struct ArrowLayer: ChartLayer {
    @Init(label: "_") public var field: FlowField
    public var spacing: Double = 24
    public var shape: chart_shape = chart_shape(corners: 3, inset: 0, roundness: 0, arm: 0, aspect: 2, turn: 0)
    public var lengths: ClosedRange<Float>
    public var radius: Float = 5
    public var colors: ColorScale
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FlowField {
    fileprivate func record(on page: ChartPage) throws(RenderingError) -> chart_flow {
        let (frame, pixels) = (page.frame, SIMD2<Double>(Double(page.target.width), Double(page.target.height)))
        let extent = SIMD2(across.upperBound - across.lowerBound, up.upperBound - up.lowerBound)
        try RenderingError.require(frame.layout == .rectangular && frame.across.transfer == .linear && frame.up.transfer == .linear && extent.min() > 0, .parameters)
        let texels = SIMD2<Double>(Double(vectors.width), Double(vectors.height)) / extent
        var record = chart_flow()
        record.corner = SIMD2<Float>(SIMD2(frame.across.lowest - across.lowerBound, up.upperBound - frame.up.highest) * texels)
        record.step = SIMD2<Float>(SIMD2(frame.across.highest - frame.across.lowest, frame.up.highest - frame.up.lowest) / pixels * texels)
        record.direction = direction
        return record
    }
}

extension ChartPage { fileprivate var density: Double { Double(target.width) / Double(area.width) } }

extension StreakLayer {
    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] { page.isPicked ? [] : try drawn(on: page, graph: &graph) }

    private func drawn(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let most = Int(chart_flow_most_steps)
        try RenderingError.require(1...most ~= steps, .capacity(steps, limit: most))
        var flow = try field.record(on: page)
        (flow.length, flow.grain, flow.steps) = (Float(length * page.density), Float(max(0.5, grain * page.density)), UInt32(steps))
        (flow.contrast, flow.ripple, flow.phase, flow.seed) = (max(0, contrast), held(ripple, in: 0...1), phase, seed)
        flow.reference = max(abs(colors.scale.lowest), abs(colors.scale.highest), .leastNormalMagnitude)
        let side = Int(chart_flow_tile)
        let noise = try page.session.resources(of: Self.self, for: seed, in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: side, height: side, pixelFormat: .r8Unorm, label: "Chart.Noise")
        }
        let grain = EffectLibrary.pass("chart_flow_noise", textures: [noise], buffers: [.value(seed)], grid: .threads(MTLSize(width: side, height: side, depth: 1)))
        try graph.prepare(noise, onSubmission: {}, { graph throws(RenderingError) in try graph.encode(grain, label: "Chart.Noise") })
        let vectors = try graph.effectTexture(like: field.vectors, format: .rgba16Float, label: "Chart.Field")
        let streaks = try graph.effectTexture(like: page.target, format: .rgba16Float, label: "Chart.Streaks")
        let picture = try graph.effectTexture(like: page.target, format: .rgba16Float, label: "Chart.Picture")
        let colored = try unsafe colors.pass(streaks, in: .x, covering: .y, toned: streaks, into: picture) { drawn in
            unsafe (drawn.record.tone, drawn.record.tones, drawn.record.encoding) = (.z, SIMD2(tones.lowerBound, tones.upperBound), page.record.encoding)
        }
        let arranged = EffectLibrary.pass(
            "chart_flow_field", textures: [vectors, field.vectors], buffers: [.value(flow)], grid: .threads(MTLSize(width: field.vectors.width, height: field.vectors.height, depth: 1)))
        let drawn = EffectLibrary.pass("chart_flow_streaks", textures: [streaks, vectors, noise], buffers: [.value(flow)])
        return [arranged, drawn, colored] + (try ImagePresentation().passes(picture, into: page.target, load: .load))
    }
}

extension ArrowLayer {
    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        var flow = try field.record(on: page)
        let (width, height) = (Float(page.area.width), Float(page.area.height))
        (flow.step, flow.spacing) = (flow.step * Float(page.density), Float(max(1, spacing)))
        flow.reference = max(abs(lengths.lowerBound), abs(lengths.upperBound), .leastNormalMagnitude)
        let places = flow.arrows(width: width, height: height)
        let (columns, rows) = (Int(places.x), Int(places.y))
        flow.columns = UInt32(columns)
        let count = columns * rows
        let arrows = try graph.buffer(of: chart_arrow.self, count: count, label: "Chart.Arrows")
        let placed = EffectLibrary.pass("chart_flow_arrows", textures: [field.vectors], buffers: [.buffer(arrows), .value(flow)], grid: .threads(MTLSize(width: columns, height: rows, depth: 1)))
        func column(_ path: PartialKeyPath<chart_arrow>, plus offset: Int = 0) throws(RenderingError) -> ChartColumn {
            try ChartColumn(arrows, of: .float32, count: count, offset: (MemoryLayout<chart_arrow>.offset(of: path) ?? 0) + offset, stride: MemoryLayout<chart_arrow>.stride)
        }
        let speed = try column(\.length)
        let marks = MarkLayer(
            MarkLayer.Rows(
                across: try column(\.at), up: try column(\.at, plus: MemoryLayout<Float>.stride), radius: .area(speed, over: lengths, radius: radius), turn: ChartChannel(try column(\.turn)),
                color: .colors(speed, on: colors)), shapes: [shape])
        let sheet = ChartFrame(across: ChartAxis(from: 0, to: Double(width)), up: ChartAxis(from: Double(height), to: 0))
        return [placed] + (try marks.passes(on: page.holding(sheet), graph: &graph))
    }
}
