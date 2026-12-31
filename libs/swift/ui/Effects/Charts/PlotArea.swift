internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PlotArea: View {
    private nonisolated struct Shown: Equatable, Sendable {
        let frame: ChartFrame
        let layers: [any ChartLayer]

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.frame == rhs.frame && lhs.layers.elementsEqual(rhs.layers) { former, latter in former.equals(latter) } }
    }

    private struct Tap: Equatable {
        let count: Int
        let place: CGPoint
    }

    private struct Hover: Equatable {
        let place: CGPoint?
        let shown: Shown?
        let size: CGSize?
    }

    @Environment(\.effectFailures) private var failures
    @State private var sample: SurfacePresentation<Shown>?
    @State private var failure: RenderingError?
    @State private var tapped: Tap?
    @State private var pointed: CGPoint?

    private static let program: MetalSurfaceProgram<Shown> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
        let (shown, page) = (drawing.state, drawing.frame)
        try shown.frame.encode(shown.layers, into: drawing.target, size: page.bounds.size, in: page.context, session: drawing.session, graph: &graph)
    }

    private nonisolated let shown: Shown
    private let configuration: MetalSurfaceConfiguration
    private let device: (any MTLDevice)?
    private let onSelection: ((Result<ChartHit?, RenderingError>) -> Void)?
    private let onPointing: ((Result<ChartHit?, RenderingError>) -> Void)?
    private let onPresentation: (@MainActor @Sendable (Result<Void, RenderingError>?) -> Void)?

    public init(
        _ frame: ChartFrame, configuration: MetalSurfaceConfiguration = .init(), device: (any MTLDevice)? = nil, onSelection: ((Result<ChartHit?, RenderingError>) -> Void)? = nil,
        onPointing: ((Result<ChartHit?, RenderingError>) -> Void)? = nil, onPresentation: (@MainActor @Sendable (Result<Void, RenderingError>?) -> Void)? = nil,
        @ListBuilder<any ChartLayer> layers: () -> [any ChartLayer]
    ) {
        shown = Shown(frame: frame, layers: layers())
        (self.configuration, self.device, self.onSelection, self.onPointing, self.onPresentation) = (configuration, device, onSelection, onPointing, onPresentation)
    }

    public var body: some View {
        MetalSurface(content, configuration: configuration, colors: shown.layers.flatMap(\.authoredColors), onPresentation: observer, onStatusChange: report)
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { tap in tapped = Tap(count: (tapped?.count ?? 0) + 1, place: tap.location) }, isEnabled: onSelection != nil)
            .onPointerSample(isEnabled: onPointing != nil, perform: follow)
            .task(id: tapped) { await answer(tapped?.place, to: onSelection) }
            .task(id: Hover(place: pointed, shown: sample?.state, size: sample?.frame.bounds.size)) { await answer(pointed, to: onPointing) }
            .onDisappear { present(nil) }
    }

    private var content: MetalSurfaceContent<Shown> { MetalSurfaceContent(state: shown, program: Self.program, cadence: .demand, device: device) }

    private var observer: (@MainActor @Sendable (SurfacePresentation<Shown>?) -> Void)? { onSelection == nil && onPointing == nil && onPresentation == nil ? nil : present }

    private func report(_ status: MetalSurfaceStatus) {
        failures?.found([status.error].compactMap(\.self))
        (sample, failure) = status.error.map { error in (nil, error) } ?? (sample, failure)
        (status.error == nil ? nil : onPresentation)?(failure.map { error in .failure(error) })
    }

    private func follow(_ pointer: PointerSample) {
        pointed = pointer.isInside ? pointer.location : nil
        (pointer.isInside ? nil : onPointing)?(.success(nil))
    }

    private func present(_ latest: SurfacePresentation<Shown>?) {
        let isPresented = (latest?.presented ?? 0) > 0
        (sample, failure) = isPresented ? (latest, nil) : (latest == nil ? nil : sample, failure)
        (latest.map { latest in latest.state == shown } ?? true ? onPresentation : nil)?(isPresented ? .success(()) : failure.map { error in .failure(error) })
    }

    private func answer(_ place: CGPoint?, to receive: ((Result<ChartHit?, RenderingError>) -> Void)?) async {
        let (asked, device) = (sample, device)
        let found: Result<ChartHit?, RenderingError>? =
            switch (place, asked) {
            case (let place?, let asked?):
                await Result { () async throws(RenderingError) in
                    try await asked.state.frame.hit(
                        at: place, of: asked.state.layers, size: asked.frame.bounds.size, raster: asked.frame.raster, in: asked.context, on: device.map(Renderer.shared(for:)))
                }
            default: nil
            }
        let isCurrent = !Task.isCancelled && sample?.state == asked?.state
        found.map { found in (isCurrent ? receive : nil)?(found) }
    }
}

extension PlotArea: nonisolated Ranged { public nonisolated func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { shown.frame.refusals(of: shown.layers, in: frame) } }
