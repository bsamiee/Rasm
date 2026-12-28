internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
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

    @Environment(\.effectFailures) private var failures
    @State private var size = CGSize(width: 1, height: 1)
    @State private var pointed: CGPoint?
    private let shown: Shown
    private let onSelection: ((Result<ChartHit?, RenderingError>) -> Void)?
    private let onPointing: ((Result<ChartHit?, RenderingError>) -> Void)?
    private let onPresentation: (@MainActor @Sendable (Result<Void, RenderingError>) -> Void)?

    public init(
        _ frame: ChartFrame, onSelection: ((Result<ChartHit?, RenderingError>) -> Void)? = nil, onPointing: ((Result<ChartHit?, RenderingError>) -> Void)? = nil,
        onPresentation: (@MainActor @Sendable (Result<Void, RenderingError>) -> Void)? = nil, @ListBuilder<any ChartLayer> layers: () -> [any ChartLayer]
    ) {
        shown = Shown(frame: frame, layers: layers())
        (self.onSelection, self.onPointing, self.onPresentation) = (onSelection, onPointing, onPresentation)
    }

    private var presented: (@MainActor @Sendable (SurfacePresentation<Shown>?) -> Void)? {
        switch onPresentation {
        case nil: nil
        case let report?:
            { @MainActor @Sendable (shown: SurfacePresentation<Shown>?) in
                switch shown?.presented {
                case .some: report(.success(()))
                case nil: ()
                }
            }
        }
    }

    public var body: some View {
        let program: MetalSurfaceProgram<Shown> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
            let (shown, page) = (drawing.state, drawing.frame)
            try shown.frame.encode(shown.layers, into: drawing.textures.destination, size: page.bounds.size, in: page.context, session: drawing.session, graph: &graph)
        }
        MetalSurface(MetalSurfaceContent(state: shown, program: program, cadence: .demand), onPresentation: presented).onStatusChange { [failures, onPresentation] status in
            failures?.found([status.error].compactMap(\.self))
            switch status.error {
            case let error?: onPresentation?(.failure(error))
            case nil: ()
            }
        }.contentShape(Rectangle()).onGeometryChange(for: CGSize.self, of: \.size) { measured in size = measured.width > 0 && measured.height > 0 ? measured : size }.gesture(
            SpatialTapGesture().onEnded { tap in Task { await answer(tap.location, to: onSelection) } }, isEnabled: onSelection != nil
        ).onPointerSample(isEnabled: onPointing != nil) { sample in pointed = sample.isInside ? sample.location : nil }.task(id: Pointed(place: pointed, shown: shown, size: size)) {
            await answer(pointed, to: onPointing)
        }
    }

    private func answer(_ place: CGPoint?, to receive: ((Result<ChartHit?, RenderingError>) -> Void)?) async {
        let found = await Result { () async throws(RenderingError) -> ChartHit? in
            switch place {
            case let place? where receive != nil: try await shown.frame.hit(at: place, of: shown.layers, size: size)
            case nil, .some: nil
            }
        }
        let wanted = Task.isCancelled ? nil : receive
        wanted?(found)
    }
}

extension PlotArea: nonisolated Ranged { public nonisolated func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { shown.frame.refusals(of: shown.layers, in: frame) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartFrame {
    public func encode(
        _ layers: [any ChartLayer], into target: any MTLTexture, size: CGSize, in context: EffectContext, session: ComputeEffectSession, load: MTLLoadAction = .clear, graph: inout PassGraph
    ) throws(RenderingError) {
        try RenderingError.require([across, up].allSatisfy { axis in (axis.scale.highest - axis.scale.lowest).isFinite }, .parameters)
        let page = ChartPage(self, size: size, into: target, in: context, session: session)
        let passes = try layers.enumerated().map { index, layer throws(RenderingError) in try layer.passes(on: page.instance(index), graph: &graph) }
        try graph.encode([Pass.render(into: target, load: load, label: "Chart.Ground")] + passes.flatMap(\.self), label: "Chart")
    }

    @concurrent public func hit(at place: CGPoint, of layers: [any ChartLayer], size: CGSize, reach: Double = 4, on renderer: Renderer? = nil) async throws(RenderingError) -> ChartHit? {
        let pointer = ChartPointer(frame: self, area: CGRect(origin: .zero, size: size), place: place, reach: max(0, reach), renderer: try renderer.orShared())
        func highest(below count: Int) async throws(RenderingError) -> ChartHit? {
            switch try await count == 0 ? nil : layers[count - 1].hit(by: pointer) {
            case let hit?: ChartHit(layer: count - 1, item: hit.item, row: hit.row, rows: hit.rows, across: hit.across, up: hit.up, value: hit.value, turn: hit.turn)
            case nil: try await count == 0 ? nil : highest(below: count - 1)
            }
        }
        return try await highest(below: layers.count)
    }
}

extension Renderer? {
    func orShared() throws(RenderingError) -> Renderer {
        switch self {
        case let renderer?: renderer
        case nil: try Renderer.shared
        }
    }
}

extension ChartLayer { package func equals(_ other: any ChartLayer) -> Bool { other as? Self == self } }
