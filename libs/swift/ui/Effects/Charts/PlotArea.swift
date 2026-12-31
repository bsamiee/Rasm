internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PlotArea: View {
    private nonisolated struct Shown: Equatable, Sendable {
        let frame: ChartFrame
        let layers: [any ChartLayer]
        let revision: UUID?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision == rhs.revision && lhs.frame == rhs.frame && lhs.layers.elementsEqual(rhs.layers) { former, latter in former.equals(latter) } }
    }

    private struct Display: Equatable {
        let sample: SurfacePresentation<Shown>

        static func == (lhs: Self, rhs: Self) -> Bool {
            let (a, b) = (lhs.sample, rhs.sample)
            return a.device === b.device && a.frame == b.frame && a.presented == b.presented && a.target == b.target && a.state == b.state
        }
    }

    private struct Request: Equatable {
        let display: Display
        let place: CGPoint
        let reach: Double
        var tap: UUID?
    }

    private struct Query: ViewModifier {
        @Environment(\.effectRenderer) private var renderer
        @State private var reply: (request: Request, result: Result<ChartHit?, RenderingError>)?

        let request: Request?
        let receive: ((Result<ChartHit?, RenderingError>) -> Void)?

        func body(content: Content) -> some View {
            content.task(id: request) {
                switch request {
                case let request?:
                    let sample = request.display.sample
                    let source = renderer.flatMap { renderer in renderer.device === sample.device ? renderer : nil }
                    let result = await Result { () async throws(RenderingError) in
                        try await sample.state.frame.hit(
                            at: request.place, of: sample.state.layers, size: sample.frame.bounds.size, reach: request.reach, raster: sample.frame.raster, in: sample.context,
                            on: source.orShared(for: sample.device))
                    }
                    reply = Task.isCancelled ? reply : (request, result)
                case nil: reply = nil
                }
            }.onChange(of: reply?.request) {
                switch reply {
                case let reply? where reply.request == request: receive?(reply.result)
                default: ()
                }
                reply = nil
            }
        }
    }

    private static let program: MetalSurfaceProgram<Shown> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
        let (shown, page) = (drawing.state, drawing.frame)
        try shown.frame.encode(shown.layers, into: drawing.target, size: page.bounds.size, in: page.context, session: drawing.session, graph: &graph)
    }

    @Environment(\.effectFailures) private var failures
    @Environment(\.effectRenderer) private var renderer

    @State private var displayed: Display?
    @State private var tapped: Request?
    @State private var pointed: CGPoint?

    private nonisolated let shown: Shown
    private let reach: Double
    private let configuration: MetalSurfaceConfiguration
    private let device: (any MTLDevice)?
    private let onSelection: ((Result<ChartHit?, RenderingError>) -> Void)?
    private let onPointing: ((Result<ChartHit?, RenderingError>) -> Void)?
    private let onPresentation: (@MainActor @Sendable (Result<Void, RenderingError>?) -> Void)?

    public init(
        _ frame: ChartFrame, configuration: MetalSurfaceConfiguration = .init(), device: (any MTLDevice)? = nil, revision: UUID? = nil, reach: Double = 4,
        onSelection: ((Result<ChartHit?, RenderingError>) -> Void)? = nil, onPointing: ((Result<ChartHit?, RenderingError>) -> Void)? = nil,
        onPresentation: (@MainActor @Sendable (Result<Void, RenderingError>?) -> Void)? = nil, @ListBuilder<any ChartLayer> layers: () -> [any ChartLayer]
    ) {
        shown = Shown(frame: frame, layers: layers(), revision: revision)
        self.reach = reach
        (self.configuration, self.device, self.onSelection, self.onPointing, self.onPresentation) = (configuration, device, onSelection, onPointing, onPresentation)
    }

    public var body: some View {
        let display = current
        let hover = onPointing == nil ? nil : pointed.flatMap { place in display.map { display in Request(display: display, place: place, reach: reach) } }
        let tap = onSelection != nil && tapped?.reach == reach && tapped?.display == display ? tapped : nil
        return MetalSurface(content, configuration: configuration, colors: shown.layers.flatMap(\.authoredColors), onPresentation: observer, onStatusChange: report).contentShape(Rectangle()).gesture(
            SpatialTapGesture().onEnded { tap in tapped = current.map { display in Request(display: display, place: tap.location, reach: reach, tap: UUID()) } }, isEnabled: onSelection != nil
        ).onPointerSample(isEnabled: onPointing != nil, perform: follow).onChange(of: shown) {
            (displayed, tapped) = (current, nil)
            (displayed == nil ? onPointing : nil)?(.success(nil))
        }.onChange(of: tap) { tapped = tap }.modifier(Query(request: tap, receive: onSelection)).modifier(Query(request: hover, receive: onPointing))
            .onDisappear {
                (displayed, tapped, pointed) = (nil, nil, nil)
                onPresentation?(nil)
                onPointing?(.success(nil))
            }
    }

    private var target: (any MTLDevice)? { device ?? renderer?.device }
    private func accepts(_ sample: SurfacePresentation<Shown>) -> Bool { sample.state == shown && (target == nil || target === sample.device) }
    private var current: Display? { displayed.flatMap { display in accepts(display.sample) ? display : nil } }
    private var content: MetalSurfaceContent<Shown> { MetalSurfaceContent(state: shown, program: Self.program, cadence: .demand, device: device) }
    private var observer: (@MainActor @Sendable (SurfacePresentation<Shown>?) -> Void)? { onSelection == nil && onPointing == nil && onPresentation == nil ? nil : present }

    private func report(_ status: MetalSurfaceStatus) {
        failures?.found([status.error].compactMap(\.self))
        status.error.map { error in
            (displayed, tapped) = (nil, nil)
            onPresentation?(.failure(error))
            onPointing?(.success(nil))
        }
    }

    private func follow(_ pointer: PointerSample) {
        pointed = pointer.isInside ? pointer.location : nil
        (pointer.isInside ? nil : onPointing)?(.success(nil))
    }

    private func present(_ latest: SurfacePresentation<Shown>?) {
        switch latest {
        case let sample? where !accepts(sample): ()
        case let sample? where sample.presented.map({ $0.isFinite && $0 > 0 }) == true && !sample.frame.bounds.isEmpty:
            (displayed, tapped) = (Display(sample: sample), nil)
            onPresentation?(.success(()))
        case .some, nil:
            (displayed, tapped) = (nil, nil)
            onPresentation?(nil)
            onPointing?(.success(nil))
        }
    }
}

extension PlotArea: nonisolated Ranged { public nonisolated func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { shown.frame.refusals(of: shown.layers, in: frame) } }
