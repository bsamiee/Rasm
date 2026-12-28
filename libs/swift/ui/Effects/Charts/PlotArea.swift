internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PlotArea: View {
    private struct Shown: Equatable, Sendable {
        let frame: ChartFrame
        let layers: [any ChartLayer]

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.frame == rhs.frame && lhs.layers.elementsEqual(rhs.layers) { former, latter in former.equals(latter) } }
    }

    private struct Pointed: Equatable {
        let place: CGPoint?
        let shown: Shown
        let size: CGSize
    }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.effectFailures) private var failures
    @State private var size = CGSize(width: 1, height: 1)
    @State private var pointed: CGPoint?
    private let shown: Shown
    private let onSelection: ((Result<ChartHit?, RenderingError>) -> Void)?
    private let onPointing: ((Result<ChartHit?, RenderingError>) -> Void)?

    public init(
        _ frame: ChartFrame, onSelection: ((Result<ChartHit?, RenderingError>) -> Void)? = nil, onPointing: ((Result<ChartHit?, RenderingError>) -> Void)? = nil,
        @ListBuilder<any ChartLayer> layers: () -> [any ChartLayer]
    ) {
        shown = Shown(frame: frame, layers: layers())
        (self.onSelection, self.onPointing) = (onSelection, onPointing)
    }

    public var body: some View {
        let program: MetalSurfaceProgram<Shown> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
            let (shown, page) = (drawing.state, drawing.frame)
            try shown.frame.encode(shown.layers, into: drawing.textures.destination, size: page.bounds.size, in: page.context, session: drawing.session, graph: &graph)
        }
        MetalSurface(MetalSurfaceContent(state: shown, program: program, cadence: .demand)).onStatusChange { [failures] status in
            switch status {
            case .faulted(let error), .unavailable(let error): failures?.found([error])
            case .idle, .preparing, .active, .paused: ()
            }
        }.contentShape(Rectangle()).onGeometryChange(for: CGSize.self, of: \.size) { measured in
            size = measured.width > 0 && measured.height > 0 ? measured : size
        }.gesture(SpatialTapGesture().onEnded { tap in Task { await answer(tap.location, to: onSelection) } }, isEnabled: onSelection != nil).onPointerSample(isEnabled: onPointing != nil) { sample in
            pointed = sample.isInside ? sample.location : nil
        }.task(id: Pointed(place: pointed, shown: shown, size: size)) { await answer(pointed, to: onPointing) }
    }

    private func answer(_ place: CGPoint?, to receive: ((Result<ChartHit?, RenderingError>) -> Void)?) async {
        let found = await Result { () async throws(RenderingError) -> ChartHit? in
            switch place {
            case let place? where receive != nil: try await shown.frame.hit(at: place, of: shown.layers, size: size, scale: displayScale)
            case nil, .some: nil
            }
        }
        let wanted = Task.isCancelled ? nil : receive
        wanted?(found)
    }
}

extension PlotArea: nonisolated Ranged { public nonisolated func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { shown.frame.refusals(of: shown.layers, in: frame) } }

// --- [FRAMES] --------------------------------------------------------------------------

extension ChartFrame {
    public func encode(
        _ layers: [any ChartLayer], into target: any MTLTexture, size: CGSize, in context: EffectContext, session: ComputeEffectSession, load: MTLLoadAction = .clear, graph: inout PassGraph
    ) throws(RenderingError) {
        try RenderingError.require([across, up].allSatisfy { axis in Float(axis.highest - axis.lowest).isFinite }, .parameters)
        let page = ChartPage(self, size: size, into: target, in: context, session: session)
        let passes = try layers.enumerated().map { index, layer throws(RenderingError) in try layer.passes(on: page.instance(index), graph: &graph) }
        try graph.encode([Pass.render(into: target, load: load, label: "Chart.Ground")] + passes.flatMap(\.self), label: "Chart")
    }

    @concurrent public func hit(
        at place: CGPoint, of layers: [any ChartLayer], size: CGSize, scale: CGFloat = 1, reach: CGFloat = 4, on renderer: Renderer? = nil
    ) async throws(RenderingError) -> ChartHit? {
        let renderer =
            switch renderer {
            case let renderer?: renderer
            case nil: try Renderer.shared
            }
        let session = ComputeEffectSession(device: renderer.device)
        let side = 2 * Int((max(0, reach) * scale).rounded(.up)) + 1
        func square(_ format: MTLPixelFormat, _ storage: MTLStorageMode) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: side, height: side, mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = ([.renderTarget, .shaderRead, .shaderWrite], storage)
            return try renderer.device.texture(descriptor, label: "Chart.Hit")
        }
        let color = try square(.rgba16Float, .private)
        let pages = try layers.indices.map { index throws(RenderingError) in
            ChartPage(self, size: size, around: place, pixel: 1 / Double(scale), into: color, numbering: try square(.r32Uint, .shared), session: session.instance(index))
        }
        let ticket = try await renderer.offscreen.submit(label: "Chart.Hit") { graph throws(RenderingError) in
            let passes = try zip(layers, pages).map { layer, page throws(RenderingError) in try layer.passes(on: page, graph: &graph) }
            let grounds = pages.compactMap { page in page.numbers.map { numbers in Pass.render(into: numbers, load: .clear, label: "Chart.Hit") } }
            try graph.encode(grounds + passes.flatMap(\.self), label: "Chart.Hit")
        }
        _ = try await ticket.completion()
        let area = CGRect(origin: .zero, size: size)
        func read(_ index: Int) async throws(RenderingError) -> ChartHit? {
            let drawn = pages[index].numbers.flatMap(Self.nearest).map { number in Int(number) - 1 }
            return try await layers[index].hit(by: ChartPointer(frame: self, area: area, place: place, values: values(at: place, in: area), drawn: drawn, renderer: renderer)).map { found in
                var hit = found
                hit.layer = index
                return hit
            }
        }
        func highest(below count: Int) async throws(RenderingError) -> ChartHit? {
            switch try await count == 0 ? nil : read(count - 1) {
            case let hit?: hit
            case nil: try await count == 0 ? nil : highest(below: count - 1)
            }
        }
        return try await highest(below: layers.count)
    }

    private static func nearest(in numbers: any MTLTexture) -> UInt32? {
        let side = numbers.width
        var held = [UInt32](repeating: 0, count: side * side)
        _ = held.withUnsafeMutableBytes { bytes in
            unsafe bytes.baseAddress.map { start in
                unsafe numbers.getBytes(start, bytesPerRow: side * MemoryLayout<UInt32>.stride, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
            }
        }
        func away(_ index: Int) -> Int {
            let (down, across) = (index / side - side / 2, index % side - side / 2)
            return down * down + across * across
        }
        return held.indices.lazy.filter { index in held[index] != 0 }.min { one, other in away(one) < away(other) }.map { index in held[index] }
    }
}

extension ChartLayer { package func equals(_ other: any ChartLayer) -> Bool { other as? Self == self } }
