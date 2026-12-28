internal import AppKit
internal import ChartsLayout
public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import QuartzCore
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ChartLayer: Equatable, Sendable {
    func passes(on page: ChartPage, graph: inout PassGraph) throws(RenderingError) -> [Pass]
    func row(at values: SIMD2<Double>, on page: ChartPage) -> Int?
}

extension ChartLayer { public func row(at _: SIMD2<Double>, on _: ChartPage) -> Int? { nil } }

@MemberwiseInit(.public) public struct ChartHit: Equatable, Sendable {
    public let layer: Int
    public let row: Int
    public let values: SIMD2<Double>
}

public struct ChartPage: Sendable {
    public let frame: ChartFrame
    public let area: CGRect
    public let target: any MTLTexture
    public let session: ComputeEffectSession
    let space: PixelColorSpace
    let record: chart_page
    private let rows: (any MTLTexture)?

    var isPicked: Bool { rows != nil }

    func holding(_ frame: ChartFrame) -> Self { Self(frame: frame, area: area, target: target, session: session, space: space, record: record, rows: rows) }

    func instance(_ index: Int) -> Self { Self(frame: frame, area: area, target: target, session: session.instance(index), space: space, record: record, rows: rows) }

    var geometry: chart_frame { frame.record(in: area) }
}

public struct PlotArea: View {
    private struct Shown: Equatable, Sendable {
        let frame: ChartFrame
        let layers: [any ChartLayer]

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.frame == rhs.frame && lhs.layers.elementsEqual(rhs.layers) { former, latter in former.equals(latter) } }
    }

    @Environment(\.displayScale) private var displayScale
    @State private var size = CGSize(width: 1, height: 1)
    private let shown: Shown
    private let onSelection: ((Result<ChartHit?, RenderingError>) -> Void)?

    public init(_ frame: ChartFrame, onSelection: ((Result<ChartHit?, RenderingError>) -> Void)? = nil, @ListBuilder<any ChartLayer> layers: () -> [any ChartLayer]) {
        shown = Shown(frame: frame, layers: layers())
        self.onSelection = onSelection
    }

    public var body: some View {
        let program: MetalSurfaceProgram<Shown> = .background(
            .session { graph, drawable, extent, _, shown, context, _, session throws(RenderingError) in
                try shown.frame.encode(shown.layers, into: drawable.texture, size: extent, in: context.destination, session: session, graph: &graph)
            })
        MetalSurface(MetalSurfaceContent(state: shown, program: program, cadence: .demand)).contentShape(Rectangle()).onGeometryChange(for: CGSize.self, of: \.size) { measured in
            size = measured.width > 0 && measured.height > 0 ? measured : size
        }.gesture(selection, isEnabled: onSelection != nil)
    }

    private var selection: some Gesture {
        SpatialTapGesture().onEnded { value in
            Task {
                let found = await Result { () async throws(RenderingError) in try await shown.frame.hit(at: value.location, of: shown.layers, size: size, scale: displayScale) }
                onSelection?(found)
            }
        }
    }
}

// --- [FRAMES] --------------------------------------------------------------------------

extension ChartFrame {
    public func encode(
        _ layers: [any ChartLayer], into target: any MTLTexture, size: CGSize, in space: PixelColorSpace, session: ComputeEffectSession, load: MTLLoadAction = .clear, graph: inout PassGraph
    ) throws(RenderingError) {
        let stored = space.stored(in: target.pixelFormat)
        let page = chart_page(width: Float(size.width), height: Float(size.height), encoding: stored.displayEncoding).covering(pixels: SIMD2(Float(target.width), Float(target.height)))
        let passes = try layers.enumerated().map { index, layer throws(RenderingError) in
            try layer.passes(
                on: ChartPage(frame: self, area: CGRect(origin: .zero, size: size), target: target, session: session.instance(index), space: stored, record: page, rows: nil), graph: &graph)
        }
        try graph.encode([Pass.render(into: target, load: load, label: "Chart.Ground")] + passes.flatMap(\.self), label: "Chart")
    }

    public func hit(at point: CGPoint, of layers: [any ChartLayer], size: CGSize, scale: CGFloat = 1, on renderer: Renderer? = nil) async throws(RenderingError) -> ChartHit? {
        let renderer = try renderer ?? Renderer.shared
        let session = ComputeEffectSession(device: renderer.device)
        let area = CGRect(origin: .zero, size: size)
        let page = chart_page(width: Float(size.width), height: Float(size.height), encoding: PixelColorSpace.extendedLinearSRGB.displayEncoding).showing(point, pixel: 1 / scale, of: size)
        let color = try renderer.device.texture(Self.pixel(.rgba16Float, storage: .private), label: "Chart.Hit")
        let pages = try layers.indices.map { index throws(RenderingError) in
            let row = try renderer.device.texture(Self.pixel(.r32Uint, storage: .shared), label: "Chart.Row")
            return (row: row, page: ChartPage(frame: self, area: area, target: color, session: session.instance(index), space: .extendedLinearSRGB, record: page, rows: row))
        }
        let ticket = try await renderer.offscreen.submit(label: "Chart.Hit") { graph throws(RenderingError) in
            let passes = try zip(layers, pages).map { layer, drawn throws(RenderingError) in try layer.passes(on: drawn.page, graph: &graph) }
            try graph.encode(pages.map { drawn in Pass.render(into: drawn.row, load: .clear, label: "Chart.Row") } + passes.flatMap(\.self), label: "Chart.Hit")
        }
        _ = try await ticket.completion()
        let values = values(at: point, in: area)
        return zip(layers, pages).enumerated().reversed().lazy.compactMap { index, member in
            let drawn = Int(Self.row(in: member.1.row)) - 1
            return (drawn >= 0 ? drawn : member.0.row(at: values, on: member.1.page)).map { row in ChartHit(layer: index, row: row, values: values) }
        }.first
    }

    private static func pixel(_ format: MTLPixelFormat, storage: MTLStorageMode) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 1, height: 1, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = ([.renderTarget, .shaderRead, .shaderWrite], storage)
        return descriptor
    }

    private static func row(in texture: any MTLTexture) -> UInt32 {
        var row: UInt32 = 0
        unsafe texture.getBytes(&row, bytesPerRow: MemoryLayout<UInt32>.stride, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return row
    }
}

extension ChartLayer { fileprivate func equals(_ other: any ChartLayer) -> Bool { other as? Self == self } }

// --- [PAGES] ---------------------------------------------------------------------------

extension chart_page {
    fileprivate func covering(pixels: SIMD2<Float>) -> Self {
        var page = self
        page.extent = pixels
        return page
    }

    fileprivate func showing(_ point: CGPoint, pixel: CGFloat, of size: CGSize) -> Self {
        var page = self
        let (across, down) = (Float(size.width / pixel), Float(size.height / pixel))
        let (x, y) = (Float(2 * point.x / size.width - 1), Float(1 - 2 * point.y / size.height))
        page.clip.rows.0 *= SIMD4(across, down, 1, 1)
        page.clip.rows.1 *= SIMD4(across, down, 1, 1)
        page.clip.rows.3 = SIMD4((page.clip.rows.3.x - x) * across, (page.clip.rows.3.y - y) * down, page.clip.rows.3.z, page.clip.rows.3.w)
        page.extent = .one
        return page
    }
}

extension ChartPage {
    func channels(_ channels: [ChartChannel], graph: borrowing PassGraph) throws(RenderingError) -> (records: [chart_channel], buffers: [any MTLBuffer]) {
        let stops = channels.map(\.stops)
        let all = stops.joined().map { stop in SIMD8(lowHalf: SIMD4(stop.share, 0, 0, 0), highHalf: stop.color) }
        let knots = try session.resources(of: ChartChannel.self, for: all, in: graph) { allocator throws(RenderingError) in
            try allocator.buffer(copying: (all.isEmpty ? [.zero] : all).map { stop in field_knot(at: stop.lowHalf.x, value: stop.highHalf) }.span, label: "Chart.Knots")
        }
        let starts = stops.lazy.map(\.count).reductions(0) { start, count in start + count }
        let records = zip(channels, starts).map { channel, start in
            let first = unsafe UnsafePointer<field_knot>(bitPattern: UInt(knots.gpuAddress) + UInt(start * MemoryLayout<field_knot>.stride))
            let rows = unsafe field_knot_rows(first: channel.stops.isEmpty ? nil : first, count: UInt32(channel.stops.count), offset: 0)
            return unsafe chart_channel(
                column: channel.column.measured(from: 0), ranks: metal_table_texture(handle: 0), response: field_response(knots: rows, blend: channel.blend, measure: .value), scale: channel.scale,
                reserved: 0)
        }
        return (records, [knots] + channels.flatMap(\.column.buffers))
    }

    func ribbons(gathering gathers: Bool, label: String, _ commands: [Pass.RenderCommand], graph: borrowing PassGraph) throws(RenderingError) -> Pass {
        let descriptor = MTL4RenderPassDescriptor.color(target, load: .load)
        let mark =
            try gathers
            ? session.resources(of: SeriesLayer.self, for: (target.width, target.height), in: graph) { _ throws(RenderingError) in
                let plane = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: target.width, height: target.height, mipmapped: false)
                (plane.usage, plane.storageMode) = (.renderTarget, .memoryless)
                return try target.device.texture(plane, label: "Chart.Ink")
            } : nil
        descriptor.attach(mark, at: 1, storing: .dontCare)
        descriptor.attach(rows, at: 2, storing: .store)
        return .render(descriptor: descriptor, label: label) { commands }
    }

    func pass(_ vertex: String, _ fragment: String, instances: Int, bindings: [Pass.Binding: Pass.Argument], constants: FunctionConstants = [:], label: String) -> Pass {
        let descriptor = MTL4RenderPassDescriptor.color(target, load: .load)
        descriptor.attach(rows, at: 1, storing: .store)
        let shader = Pass.RenderShader.functions(
            vertex: vertex, fragment: fragment, library: .bundle(EffectLibrary.bundle),
            constants: FunctionConstants(constants.values.merging([Int(chart_constant.identified.rawValue): .bool(isPicked)]) { stated, _ in stated }), blendModes: [.premultipliedAlpha, .disabled])
        return .render(descriptor: descriptor, label: label) { Pass.RenderCommand.draw(shader, .primitives(.triangleStrip, vertexCount: 4, instances: instances), sharedBindings: bindings) }
    }
}

extension MTL4RenderPassDescriptor {
    fileprivate func attach(_ texture: (any MTLTexture)?, at index: Int, storing action: MTLStoreAction) {
        colorAttachments[index].texture = texture
        (colorAttachments[index].loadAction, colorAttachments[index].storeAction) = texture == nil ? (.dontCare, .dontCare) : (.clear, action)
        colorAttachments[index].clearColor = MTLClearColorMake(0, 0, 0, 0)
    }
}
