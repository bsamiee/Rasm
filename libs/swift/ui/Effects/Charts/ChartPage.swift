internal import Algorithms
public import ChartsLayout
internal import Color
internal import Concurrency
internal import CoreGraphics
public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ChartLayer: Equatable, Ranged<EffectFrame>, Sendable {
    var authoredColors: [EffectColor] { get }

    func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass]

    func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit?
}

extension ChartLayer {
    public var authoredColors: [EffectColor] { [] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { [] }
    public func hit(by _: ChartPointer) throws(RenderingError) -> ChartHit? { nil }

    func equals(_ other: any ChartLayer) -> Bool { other as? Self == self }
}

@MemberwiseInit(.public) public struct ChartHit: Equatable, Sendable {
    public var layer: Int = 0
    public var item: Int = 0
    public var row: Int
    public var rows: Int = 1
    public var across: ClosedRange<Double>
    public var up: ClosedRange<Double>
    public var value: Double? = nil
    public var turn: Angle? = nil
}

extension ChartHit {
    init?(item: Int = 0, row: Int, across: Double?, up: Double?) {
        switch (across, up) {
        case (let x?, let y?): self.init(item: item, row: row, across: x...x, up: y...y, value: y)
        default: return nil
        }
    }
}

public struct ChartPointer: Sendable {
    public private(set) var frame: ChartFrame
    public let area: CGRect
    public let place: CGPoint
    public private(set) var reach: Double
    public let renderer: Renderer
    public let context: EffectContext
    public let pixelSize: CGSize
    let ring: FrameRing

    public var values: SIMD2<Double> { frame.values(at: place, in: area) }
    public var geometry: chart_frame { frame.record(in: area) }

    consuming func holding(_ frame: ChartFrame, reach: Double? = nil) -> Self {
        (self.frame, self.reach) = (frame, reach ?? self.reach)
        return self
    }
}

extension ChartPointer {
    func nearest<Sample: Sendable>(in rows: Range<Int>, _ measure: @escaping @Sendable (Int) -> (sample: Sample, away: Double)?) async throws(RenderingError) -> (sample: Sample, away: Double)? {
        let found = try await rows.chunks(ofCount: 4096).concurrentMap { [reach] rows async throws(RenderingError) -> (sample: Sample, away: Double)? in
            try RenderingError.checkCancellation()
            return rows.reversed().lazy.compactMap(measure).filter { $0.away <= reach }.min { one, other in one.away < other.away }
        }
        return found.reversed().compacted().min { one, other in one.away < other.away }
    }

    func pick(
        reading source: (cell: SIMD2<UInt32>, picture: any MTLTexture)? = nil, _ draw: (ChartPage, inout PassGraph) throws(RenderingError) -> [Pass]
    ) async throws(RenderingError) -> SIMD4<Float>? {
        let found = try await filled(source == nil ? 1 : 2, of: SIMD4<Float>.self) { found, graph throws(RenderingError) in
            let target = try graph.texture(.plane(.rgba16Float, over: .one, usage: [.shaderRead, .shaderWrite, .renderTarget]), label: "Chart.Pick")
            let page = ChartPage(frame, size: area.size, into: target, in: context, session: ComputeEffectSession(ring: ring), under: self)
            let reads = [read(.zero, of: target, into: found)] + [source.map { cell, picture in read(cell, of: picture, into: found, slot: 1) }].compactMap(\.self)
            try graph.encode([Pass.render(into: target, load: .clear, label: "Chart.Pick")] + draw(page, &graph) + reads, label: "Chart.Pick")
        }
        return try unsafe found.withRows(of: SIMD4<Float>.self) { rows in rows[0].w > 0 ? rows[rows.count - 1] : nil }
    }

    func texel(at cell: SIMD2<UInt32>, of picture: any MTLTexture) async throws(RenderingError) -> SIMD4<Float> {
        let found = try await filled(1, of: SIMD4<Float>.self) { found, graph throws(RenderingError) in try graph.encode([read(cell, of: picture, into: found)], label: "Chart.Cell") }
        return try unsafe found.withRows(of: SIMD4<Float>.self) { $0[0] }
    }

    func filled<Row: BitwiseCopyable>(_ count: Int, of _: Row.Type, _ fill: (any MTLBuffer, inout PassGraph) throws(RenderingError) -> Void) async throws(RenderingError) -> any MTLBuffer {
        let rows = try renderer.device.buffer(of: Row.self, count: count, options: .storageModeShared, label: "Chart.Read")
        let ticket = try await ring.submit(label: "Chart.Read") { graph throws(RenderingError) in try fill(rows, &graph) }
        _ = try await ticket.completion()
        try RenderingError.checkCancellation()
        return rows
    }

    private func read(_ cell: SIMD2<UInt32>, of picture: any MTLTexture, into found: any MTLBuffer, slot: Int = 0) -> Pass {
        let stride = MemoryLayout<SIMD4<Float>>.stride
        return EffectLibrary.pass(
            "chart_cell_read", textures: [picture], buffers: [.buffer(found, offset: slot * stride, length: stride), .value(cell)], grid: .threads(MTLSize(width: 1, height: 1, depth: 1)))
    }
}

extension PassGraph {
    mutating func chartBuffers<Role: Hashable, Output>(
        label: String, size: @escaping (Role) -> Int, _ assemble: ((Role) throws(RenderingError) -> any MTLBuffer) throws(RenderingError) -> Output
    ) throws(RenderingError) -> (output: Output, writing: [Role: Pass.Plan.Resource]) {
        var writing: [Role: Pass.Plan.Resource] = [:]
        let output = try assemble { role throws(RenderingError) in
            let bytes = size(role)
            try RenderingError.require(bytes > 0 && bytes <= commandQueue.device.maxBufferLength, .parameters)
            let made = try buffer(of: UInt8.self, count: bytes, label: label)
            writing[role] = .buffer(made)
            return made
        }
        return (output, writing)
    }
}

public struct ChartPage: Sendable {
    public private(set) var frame: ChartFrame
    public let area: CGRect
    public let pixelSize: CGSize
    public let target: any MTLTexture
    public let context: EffectContext
    public let space: PixelColorSpace
    public private(set) var session: ComputeEffectSession
    public let placement: chart_page
    private let raster: CGRect

    public var geometry: chart_frame { frame.record(in: area) }

    var points: SIMD2<Int> { SIMD2(Int(area.width.rounded(.up)), Int(area.height.rounded(.up))) }

    consuming func holding(_ frame: ChartFrame) -> Self {
        self.frame = frame
        return self
    }

    consuming func instance(_ index: Int) -> Self {
        session = session.instance(index)
        return self
    }
}

extension ChartPage {
    init(_ frame: ChartFrame, size: CGSize, into target: any MTLTexture, in context: EffectContext, session: ComputeEffectSession, under pointer: ChartPointer? = nil) {
        (self.frame, self.target, self.session, self.context) = (frame, target, session, context)
        space = context.destination.stored(in: target.pixelFormat)
        area = CGRect(origin: .zero, size: size)
        let pitch = pointer?.pixelSize ?? EffectFrame(bounds: area, context: context, raster: SIMD2(target.width, target.height)).pixelSize
        let corner = pointer.map { pointer in CGPoint(x: 0.5 - pointer.place.x / pitch.width, y: 0.5 - pointer.place.y / pitch.height) } ?? .zero
        (pixelSize, raster) = (pitch, CGRect(origin: corner, size: CGSize(width: size.width / pitch.width, height: size.height / pitch.height)))
        var placement = chart_page(width: Float(size.width), height: Float(size.height), encoding: space.displayEncoding)
        placement.extent = SIMD2(Float(target.width), Float(target.height))
        self.placement = placement
    }

    func ink(_ color: SIMD4<Float>) -> SIMD4<Float> {
        let linear = Gamut.sRGB.convert(SIMD3(Double(color.x), Double(color.y), Double(color.z)), to: space.gamut)
        return SIMD4(SIMD3<Float>(space == space.linear ? linear : space.gamut.encode(linear)), color.w)
    }

    @safe func drawn<Record: BitwiseCopyable & Sendable>(
        _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int, _ record: Record,
        by table: ChartTable, reading supplied: [chart_ink_role: Pass.Plan.Resource?] = [:]
    ) -> Pass {
        .plan(
            Pass.Plan(
                planner, record, reading: supplied.merging([.knots: table.knots]) { stated, _ in stated }, writing: [.picture: .texture(target)], library: EffectLibrary.planLibrary,
                reaching: table.buffers))
    }

    func scaled(
        _ values: any MTLTexture, over lattice: chart_lattice? = nil, colors: ColorScale, tinted tints: (any MTLTexture)? = nil, lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil,
        edge: chart_edge = chart_edge(), sizing: Float = 0, in channel: field_lane = .x, covering coverage: field_lane = .y, covered: (any MTLTexture)? = nil, weight: field_lane? = nil,
        graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let picture = try graph.effectTexture(like: target, format: .rgba16Float, label: "Chart.Picture")
        let extent = SIMD2(Float(target.width), Float(target.height))
        let scale = SIMD2(Float(1 / pixelSize.width), Float(1 / pixelSize.height))
        var colors = colors
        colors.missing.hatch.origin += SIMD2(Float(raster.minX), -Float(raster.minY))
        var laid = unsafe chart_scaled(colors.scale, columns: UInt32(values.width), rows: UInt32(values.height), width: extent.x, height: extent.y)
        unsafe laid.frame = lattice == nil ? laid.frame : frame.record(in: raster)
        unsafe laid.lattice = lattice ?? laid.lattice
        unsafe laid.edge = chart_edge(corners: edge.corners * scale.min(), gap: edge.gap * scale, least: edge.least * scale)
        unsafe (laid.sizing, laid.encoding, laid.tone) = (sizing, placement.encoding, .z)
        return try unsafe [colors.pass(values, in: channel, covering: coverage, covered: covered, weight: weight, lit: light, tinted: tints, into: picture, laid: laid, resolving: context)]
            + ImagePresentation().passes(picture, into: target, load: .load)
    }
}
