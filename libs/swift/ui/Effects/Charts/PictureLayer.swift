public import ChartsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PictureLayer: ChartLayer {
    @Init(label: "_") public var values: any MTLTexture
    public var across: ClosedRange<Double>
    public var up: ClosedRange<Double>
    public var colors: ColorScale
    public var columns: Range<Int>? = nil
    public var cell: chart_cell = .rectangular
    public var edge: chart_edge = chart_edge()
    public var sizing: Float = 0
    public var lane: field_lane = .x
    public var coverage: field_lane = .w

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.values === rhs.values && lhs.across == rhs.across && lhs.up == rhs.up && lhs.colors == rhs.colors && lhs.columns == rhs.columns && lhs.cell == rhs.cell && lhs.edge == rhs.edge
            && lhs.sizing == rhs.sizing && lhs.lane == rhs.lane && lhs.coverage == rhs.coverage
    }
}

public struct PictureRing: Sendable {
    public let texture: any MTLTexture
    public let head: Int
    public let count: Int

    private init(texture: any MTLTexture, head: Int, count: Int) { (self.texture, self.head, self.count) = (texture, head, count) }

    public init(columns: Int, rows: Int, on device: any MTLDevice) throws(RenderingError) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: columns, height: rows, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
        self.init(texture: try device.texture(descriptor, label: "Chart.Ring"), head: 0, count: 0)
    }

    public var columns: Range<Int> { count == texture.width ? head..<(head + count) : 0..<count }

    public func appending(_ column: ChartColumn) throws(RenderingError) -> (next: Self, pass: Pass) {
        try RenderingError.require(column.count.map { count in count >= texture.height } ?? true, .parameters)
        let cells = chart_cells(values: column.measured(from: 0), columns: 1, left: UInt32(head), top: 0, reserved: 0)
        let read = column.buffers.map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)) }
        let pass = EffectLibrary.pass("chart_cells_stored", textures: [texture], buffers: [.value(cells, accesses: read)], grid: .threads(MTLSize(width: 1, height: texture.height, depth: 1)))
        return (Self(texture: texture, head: (head + 1) % texture.width, count: min(count + 1, texture.width)), pass)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PictureLayer {
    private var shown: Range<Int> { columns ?? 0..<values.width }

    private func lattice(on frame: ChartFrame) -> chart_lattice {
        let (right, above) = (frame.across.origin, frame.up.origin)
        return chart_lattice(
            across: value_scale(from: Float(across.lowerBound - right), to: Float(across.upperBound - right)), up: value_scale(from: Float(up.lowerBound - above), to: Float(up.upperBound - above)),
            columns: UInt32(shown.count), rows: UInt32(values.height), first: UInt32(shown.lowerBound), cell: cell)
    }

    public func row(at values: SIMD2<Double>, on page: ChartPage) -> Int? { lattice(on: page.frame).row(at: SIMD2(values.x - page.frame.across.origin, values.y - page.frame.up.origin)) }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        try RenderingError.require(shown.lowerBound >= 0 && !shown.isEmpty && shown.count <= values.width, .parameters)
        return page.isPicked ? [] : try page.scaled(values, over: lattice(on: page.frame), colors: colors, edge: edge, sizing: sizing, in: lane, covering: coverage, graph: &graph)
    }
}

extension ChartPage {
    func scaled(
        _ values: any MTLTexture, over lattice: chart_lattice, colors: ColorScale, tinted tints: (any MTLTexture)? = nil, edge: chart_edge, sizing: Float, in lane: field_lane,
        covering coverage: field_lane, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let picture = try graph.effectTexture(like: target, format: .rgba16Float, label: "Chart.Picture")
        let scale = SIMD2<Float>(Float(target.width / area.width), Float(target.height / area.height))
        let geometry = frame.record(in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        let drawn = try unsafe colors.pass(values, in: lane, covering: coverage, into: picture) { drawn in
            unsafe (drawn.record.frame, drawn.record.lattice, drawn.record.edge) = (geometry, lattice, edge.scaled(by: scale))
            unsafe (drawn.record.sizing, drawn.record.encoding, drawn.tints) = (held(sizing, in: 0...1), record.encoding, tints)
        }
        return try [drawn] + ImagePresentation().passes(picture, into: target, load: .load)
    }
}

extension chart_edge { fileprivate func scaled(by scale: SIMD2<Float>) -> Self { Self(corners: corners * min(scale.x, scale.y), gap: gap * scale, least: least * scale) } }
