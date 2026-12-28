public import ChartsLayout
internal import Color
public import CoreGraphics
public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ChartLayer: Equatable, Ranged<EffectFrame>, Sendable {
    func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass]

    func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit?
}

extension ChartLayer {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { [] }

    public func hit(by pointer: ChartPointer) async throws(RenderingError) -> ChartHit? {
        pointer.drawn.map { row in ChartHit(row: row, across: pointer.values.x...pointer.values.x, up: pointer.values.y...pointer.values.y) }
    }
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

public struct ChartPointer: Sendable {
    public let frame: ChartFrame
    public let area: CGRect
    public let place: CGPoint
    public let values: SIMD2<Double>
    public let drawn: Int?
    public let renderer: Renderer
}

public struct ChartPage: Sendable {
    public private(set) var frame: ChartFrame
    public let area: CGRect
    public let pixel: Double
    public let target: any MTLTexture
    public let context: EffectContext
    public let space: PixelColorSpace
    public private(set) var session: ComputeEffectSession
    public let placement: chart_page
    public let numbers: (any MTLTexture)?

    public var isNumbered: Bool { numbers != nil }

    public var geometry: chart_frame { frame.record(in: area) }

    func holding(_ frame: ChartFrame) -> Self {
        var page = self
        page.frame = frame
        return page
    }

    func instance(_ index: Int) -> Self {
        var page = self
        page.session = session.instance(index)
        return page
    }
}

extension ListedRecord where Self: BitwiseCopyable {
    static func refusals(of number: Float, at member: KeyPath<Self, Float>) -> [RenderingError.Refusal] { [parameter(member)?.refusal(of: Double(number))].compactMap(\.self) }
}

// --- [PAGES] ---------------------------------------------------------------------------

extension ChartPage {
    init(_ frame: ChartFrame, size: CGSize, into target: any MTLTexture, in context: EffectContext, session: ComputeEffectSession) {
        (self.frame, self.target, self.session, self.context, numbers) = (frame, target, session, context, nil)
        space = context.destination.stored(in: target.pixelFormat)
        (area, pixel) = (CGRect(origin: .zero, size: size), Double(size.width) / Double(target.width))
        var placement = chart_page(width: Float(size.width), height: Float(size.height), encoding: space.displayEncoding)
        placement.extent = SIMD2(Float(target.width), Float(target.height))
        self.placement = placement
    }

    init(_ frame: ChartFrame, size: CGSize, around point: CGPoint, pixel: Double, into target: any MTLTexture, numbering numbers: any MTLTexture, session: ComputeEffectSession) {
        (self.frame, self.target, self.numbers, self.session, self.pixel) = (frame, target, numbers, session, pixel)
        (area, context, space) = (CGRect(origin: .zero, size: size), .idle, .extendedLinearSRGB)
        let (width, height) = (pixel * Double(target.width), pixel * Double(target.height))
        var placement = chart_page(width: Float(width), height: Float(height), encoding: space.displayEncoding)
        placement.clip.rows.3 = SIMD4(Float(-2 * point.x / width), Float(2 * point.y / height), 0, 1)
        placement.extent = SIMD2(Float(target.width), Float(target.height))
        self.placement = placement
    }

    func ink(_ color: SIMD4<Float>) -> SIMD4<Float> {
        let linear = Gamut.sRGB.convert(SIMD3(Double(color.x), Double(color.y), Double(color.z)), to: space.gamut)
        return SIMD4(SIMD3<Float>(space == space.linear ? linear : space.gamut.encode(linear)), color.w)
    }
}

// --- [DRAWING] -------------------------------------------------------------------------

extension ChartPage {
    func channels(_ channels: [ChartChannel], graph: borrowing PassGraph) throws(RenderingError) -> (records: [chart_channel], buffers: [any MTLBuffer]) {
        let all = channels.flatMap { channel in
            channel.stops.map { stop in SIMD8(lowHalf: SIMD4(stop.share, 0, 0, 0), highHalf: stop.color.sRGB(in: context).faded(by: channel.opacity)) }
        }
        let knots = try session.resources(of: ChartChannel.self, for: all, in: graph) { allocator throws(RenderingError) in
            try allocator.buffer(copying: (all.isEmpty ? [.zero] : all).map { stop in field_knot(at: stop.lowHalf.x, value: stop.highHalf) }.span, label: "Chart.Knots")
        }
        let starts = channels.lazy.map(\.stops.count).reductions(0) { start, count in start + count }
        let records = zip(channels, starts).map { channel, start in
            let first = unsafe UnsafePointer<field_knot>(bitPattern: UInt(knots.gpuAddress) + UInt(start * MemoryLayout<field_knot>.stride))
            let rows = unsafe field_knot_rows(first: channel.stops.isEmpty ? nil : first, count: UInt32(channel.stops.count), offset: 0)
            return unsafe chart_channel(
                column: channel.column.measured(from: 0), ranks: metal_table_texture(handle: 0), response: field_response(knots: rows, blend: channel.blend, measure: .value), scale: channel.scale,
                reserved: 0)
        }
        return (records, [knots] + channels.flatMap(\.column.buffers))
    }

    func pass(_ vertex: String, _ fragment: String, _ corners: Pass.Draw, bindings: [Pass.Binding: Pass.Argument], constants: [Int: FunctionConstantValue] = [:], label: String) -> Pass {
        let descriptor = MTL4RenderPassDescriptor.color(target, load: .load)
        descriptor.colorAttachments[1]?.texture = numbers
        (descriptor.colorAttachments[1]?.loadAction, descriptor.colorAttachments[1]?.storeAction) = numbers == nil ? (.dontCare, .dontCare) : (.load, .store)
        let shader = Pass.RenderShader.functions(
            vertex: vertex, fragment: fragment, library: .bundle(EffectLibrary.bundle),
            constants: constants.merging([Int(chart_constant.identified.rawValue): .bool(isNumbered)]) { stated, _ in stated }, blendModes: [.premultipliedAlpha, .disabled])
        return .render(descriptor: descriptor, label: label) { Pass.RenderCommand.draw(shader, corners, sharedBindings: bindings) }
    }

    func scaled(
        _ values: any MTLTexture, over lattice: chart_lattice, colors: ColorScale, tinted tints: (any MTLTexture)? = nil, edge: chart_edge, sizing: Float, in lane: field_lane,
        covering coverage: field_lane, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let picture = try graph.effectTexture(like: target, format: .rgba16Float, label: "Chart.Picture")
        let scale = SIMD2<Float>(Float(Double(target.width) / Double(area.width)), Float(Double(target.height) / Double(area.height)))
        var laid = unsafe chart_scaled(colors.scale, columns: lattice.columns, rows: lattice.rows, width: Float(target.width), height: Float(target.height))
        unsafe (laid.frame, laid.lattice) = (frame.record(in: CGRect(x: 0, y: 0, width: target.width, height: target.height)), lattice)
        unsafe laid.edge = chart_edge(corners: edge.corners * min(scale.x, scale.y), gap: edge.gap * scale, least: edge.least * scale)
        unsafe (laid.sizing, laid.encoding) = (sizing, placement.encoding)
        return try unsafe [colors.pass(values, in: lane, covering: coverage, tinted: tints, into: picture, laid: laid, resolving: context)] + ImagePresentation().passes(picture, into: target, load: .load)
    }
}

// --- [READING] -------------------------------------------------------------------------

extension ChartPointer {
    func hit(row: Int, of ranges: (across: (ChartColumn, ChartColumn), up: (ChartColumn, ChartColumn)), value: ChartColumn, turn: ChartColumn? = nil) async throws(RenderingError) -> ChartHit? {
        func interval(_ ends: (ChartColumn, ChartColumn)) async throws(RenderingError) -> ClosedRange<Double>? {
            let (low, high) = (try await ends.0.number(at: row, on: renderer), try await ends.1.number(at: row, on: renderer))
            return low.flatMap { low in high.map { high in min(low, high)...max(low, high) } }
        }
        let (across, up) = (try await interval(ranges.across), try await interval(ranges.up))
        let value = try await value.count == nil ? nil : value.number(at: row, on: renderer)
        let turn = try await turn?.number(at: row, on: renderer).map { turn in Angle.radians(turn) }
        return across.flatMap { across in up.map { up in ChartHit(row: row, across: across, up: up, value: value, turn: turn) } }
    }

    func texel(
        at cell: SIMD2<UInt32>, of picture: @Sendable (ComputeEffectSession, inout PassGraph) throws(RenderingError) -> (any MTLTexture)?
    ) async throws(RenderingError) -> SIMD4<Float>? {
        let found = try renderer.device.buffer(copying: SIMD4<Float>(repeating: .nan), label: "Chart.Cell")
        let session = ComputeEffectSession(device: renderer.device)
        let ticket = try await renderer.offscreen.submit(label: "Chart.Cell") { graph throws(RenderingError) in
            let read = try picture(session, &graph).map { texture in
                EffectLibrary.pass("chart_cell_read", textures: [texture], buffers: [.buffer(found), .value(cell)], grid: .threads(MTLSize(width: 1, height: 1, depth: 1)))
            }
            try graph.encode([read].compactMap(\.self), label: "Chart.Cell")
        }
        _ = try await ticket.completion()
        let texel = unsafe found.contents().load(as: SIMD4<Float>.self)
        return texel.w.isNaN && texel.x.isNaN ? nil : texel
    }
}
