public import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ChartPicture: Equatable, Sendable {
    public enum Rows: Equatable, Sendable {
        case rising
        case falling
    }

    @Init(label: "_") public var texture: any MTLTexture
    public var across: ClosedRange<Double>
    public var up: ClosedRange<Double>
    public var rows: Rows = .rising
    public var columns: Range<Int>? = nil

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.texture === rhs.texture && lhs.across == rhs.across && lhs.up == rhs.up && lhs.rows == rhs.rows && lhs.columns == rhs.columns
    }
}

@MemberwiseInit(.public) public struct PictureLayer: ChartLayer {
    @Init(label: "_") public var picture: ChartPicture
    public var colors: ColorScale
    public var shape: chart_cell = .rectangular
    public var edge: chart_edge = chart_edge()
    public var sizing: Float = 0
    public var lane: field_lane = .x
    public var coverage: field_lane = .w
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

extension ChartPicture {
    func lattice(on frame: ChartFrame, shaped shape: chart_cell = .rectangular) -> chart_lattice {
        let shown = columns ?? 0..<texture.width
        let (left, right) = (Float(across.lowerBound - frame.across.origin), Float(across.upperBound - frame.across.origin))
        let (low, high) = (Float(up.lowerBound - frame.up.origin), Float(up.upperBound - frame.up.origin))
        return chart_lattice(
            across: value_scale(from: left, to: right), up: rows == .rising ? value_scale(from: low, to: high) : value_scale(from: high, to: low), columns: UInt32(shown.count),
            rows: UInt32(texture.height), first: UInt32(shown.lowerBound), cell: shape, merged: .init(), area: 0)
    }

    func texel(by pointer: ChartPointer, shaped shape: chart_cell = .rectangular) async throws(RenderingError) -> (cell: SIMD2<UInt32>, lattice: chart_lattice, held: SIMD4<Float>)? {
        let lattice = lattice(on: pointer.frame, shaped: shape)
        switch lattice.cell(at: pointer.values, in: pointer.frame) {
        case let cell?:
            let place = SIMD2((cell.x + lattice.first) % UInt32(texture.width), cell.y)
            return try await pointer.texel(at: place) { _, _ in texture }.map { held in (cell, lattice, held) }
        case nil: return nil
        }
    }
}

extension PictureLayer {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { unsafe colors.refusals + edge.refusals + chart_scaled.refusals(of: sizing, at: \.sizing) }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        let shown = picture.columns ?? 0..<picture.texture.width
        try RenderingError.require(shown.lowerBound >= 0 && !shown.isEmpty && shown.count <= picture.texture.width, .parameters)
        return page.isNumbered
            ? [] : try page.scaled(picture.texture, over: picture.lattice(on: page.frame, shaped: shape), colors: colors, edge: edge, sizing: sizing, in: lane, covering: coverage, graph: &graph)
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        func read(_ lane: field_lane, of texel: SIMD4<Float>) -> Float {
            lane == .luminance ? (texel * SIMD4(0.2126, 0.7152, 0.0722, 0)).sum() : texel[Int(lane.rawValue) & 3]
        }
        return try await picture.texel(by: pointer, shaped: shape).flatMap { cell, lattice, held in
            let value = read(lane, of: held)
            return read(coverage, of: held) > 0 ? lattice.hit(in: cell, rows: 1, value: value.isNaN ? nil : Double(value), on: pointer.frame) : nil
        }
    }
}
