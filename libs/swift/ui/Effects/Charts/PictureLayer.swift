public import ChartsLayout
internal import Color
internal import Concurrency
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
    public var revision: UInt64 = 0

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.texture === rhs.texture && lhs.across == rhs.across && lhs.up == rhs.up && lhs.rows == rhs.rows && lhs.columns == rhs.columns && lhs.revision == rhs.revision
    }
}

extension ChartPicture {
    private struct Cell: Hashable, Sendable {
        let texture: ObjectIdentifier
        let revision: UInt64
        let place: SIMD2<UInt32>
    }

    private static let reads = SharedTasks<Cell, SIMD4<Float>, RenderingError>()

    func lattice(on frame: ChartFrame, shaped shape: chart_cell = .rectangular) throws(RenderingError) -> chart_lattice {
        let shown = columns ?? 0..<texture.width
        func scale(_ start: Double, _ end: Double, from origin: Double) -> shading_value_scale { shading_value_scale(from: Float(start - origin), to: Float(end - origin)) }
        let horizontal = scale(across.lowerBound, across.upperBound, from: frame.across.origin)
        let vertical = rows == .rising ? scale(up.lowerBound, up.upperBound, from: frame.up.origin) : scale(up.upperBound, up.lowerBound, from: frame.up.origin)
        try RenderingError.require(shown.lowerBound >= 0 && !shown.isEmpty && shown.count <= texture.width && horizontal.isProjectable && vertical.isProjectable, .parameters)
        return chart_lattice(
            across: horizontal, up: vertical, columns: UInt32(shown.count), rows: UInt32(texture.height), first: UInt32(shown.lowerBound % texture.width), cell: shape, merged: .init(), area: 0)
    }

    func texel(
        by pointer: ChartPointer, shaped shape: chart_cell = .rectangular, drawing draw: ((ChartPage, inout PassGraph) throws(RenderingError) -> [Pass])? = nil
    ) async throws(RenderingError) -> (cell: SIMD2<UInt32>, lattice: chart_lattice, held: SIMD4<Float>)? {
        let lattice = try lattice(on: pointer.frame, shaped: shape)
        switch lattice.cell(at: pointer.values, in: pointer.frame) {
        case let cell?:
            let place = SIMD2((cell.x + lattice.first) % UInt32(texture.width), cell.y)
            let held: SIMD4<Float>? =
                switch draw {
                case let draw?: try await pointer.pick(reading: (place, texture), draw)
                case nil:
                    try await Self.reads.value(for: Cell(texture: ObjectIdentifier(texture), revision: revision, place: place)) { [texture] () async throws(RenderingError) in
                        try await pointer.texel(at: place, of: texture)
                    }
                }
            return held.map { (cell, lattice, $0) }
        case nil: return nil
        }
    }
}

@MemberwiseInit(.public) public struct PictureLayer: ChartLayer {
    @Init(label: "_") public var picture: ChartPicture
    public var colors: ColorScale
    public var shape: chart_cell = .rectangular
    public var edge: chart_edge = chart_edge()
    public var sizing: Float = 0
    public var channel: field_lane = .x
    public var coverage: field_lane = .w
    public var covered: ChartPicture? = nil
    public var weight: field_lane? = nil
}

extension PictureLayer {
    public var authoredColors: [EffectColor] { colors.authoredColors }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { unsafe colors.refusals + edge.refusals + chart_scaled.refusals(of: sizing, at: \.sizing) }

    public func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass] {
        try page.scaled(
            picture.texture, over: picture.lattice(on: page.frame, shaped: shape), colors: colors, edge: edge, sizing: sizing, in: channel, covering: coverage, covered: covered?.texture,
            weight: weight, graph: &graph)
    }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        func read(_ channel: field_lane, of texel: SIMD4<Float>) -> Float {
            channel == .luminance ? (SIMD3(texel.x, texel.y, texel.z) * Gamut.sRGB.luminanceWeights).sum() : texel[Int(channel.rawValue) & 3]
        }
        return try await picture.texel(by: pointer, shaped: shape, drawing: passes(on:graph:)).map { cell, lattice, texel in
            let value = read(channel, of: texel)
            return lattice.hit(in: cell, rows: 1, value: value.isFinite ? Double(value) : nil, on: pointer.frame)
        }
    }
}

public struct PictureRing: Sendable {
    public let texture: any MTLTexture
    public let head: Int
    public let count: Int
    public let revision: UInt64

    public init(columns: Int, rows: Int, on device: any MTLDevice) throws(RenderingError) { self.init(texture: try device.texture(.plane(.r32Float, over: SIMD2(columns, rows)), label: "Chart.Ring")) }

    private init(texture: any MTLTexture, head: Int = 0, count: Int = 0, revision: UInt64 = 0) { (self.texture, self.head, self.count, self.revision) = (texture, head, count, revision) }

    public var columns: Range<Int> { count == texture.width ? head..<(head + count) : 0..<count }

    public func appending(_ column: ChartColumn) throws(RenderingError) -> (next: Self, pass: Pass) {
        try RenderingError.require(column.count.map { count in count >= texture.height } ?? true, .parameters)
        let cells = chart_cells(values: column.measured(), columns: 1, left: UInt32(head), top: 0, reserved: 0)
        let read = column.buffers.map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)) }
        let pass = EffectLibrary.pass("chart_cells_stored", textures: [texture], buffers: [.value(cells, accesses: read)], grid: .threads(MTLSize(width: 1, height: texture.height, depth: 1)))
        return (Self(texture: texture, head: (head + 1) % texture.width, count: min(count + 1, texture.width), revision: revision &+ 1), pass)
    }
}
