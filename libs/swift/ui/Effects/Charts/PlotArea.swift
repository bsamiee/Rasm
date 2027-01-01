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

    private struct Request: Equatable {
        let display: SurfacePresentation<Shown>
        let place: CGPoint
        let reach: Double
        var tap: UUID?
    }

    private struct Target: Equatable {
        let shown: Shown
        let device: ObjectIdentifier?
        let configuration: MetalSurfaceConfiguration
    }

    private static let program: MetalSurfaceProgram<Shown> = .encoder(on: .sharedRunLoop()) { graph, drawing throws(RenderingError) in
        let (shown, page) = (drawing.state, drawing.frame)
        try shown.frame.encode(shown.layers, into: drawing.target, size: page.bounds.size, in: page.context, session: drawing.session, graph: &graph)
    }

    @Environment(\.effectRenderer) private var renderer

    @State private var mounted: Target?
    @State private var displayed: SurfacePresentation<Shown>?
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
        let (selection, pointing) = (tap, hover)
        MetalSurface(content, configuration: configuration, colors: shown.layers.flatMap(\.authoredColors), onPresentation: present, onStatusChange: report).contentShape(Rectangle()).gesture(
            SpatialTapGesture().onEnded { tap in tapped = current.map { display in Request(display: display, place: tap.location, reach: reach, tap: UUID()) } }, isEnabled: onSelection != nil
        ).onPointerSample(isEnabled: onPointing != nil, perform: follow).onChange(of: target, initial: true) { _, next in
            let clear = displayed != nil
            (mounted, displayed, tapped) = (next, nil, nil)
            (clear ? onPointing : nil)?(.success(nil))
        }.onChange(of: onSelection == nil ? nil : reach) { tapped = nil }.task(id: selection) { await query(selection, current: tap, receive: onSelection) }.task(id: pointing) {
            await query(pointing, current: hover, receive: onPointing)
        }.onDisappear {
            (mounted, displayed, tapped, pointed) = (nil, nil, nil, nil)
            onPresentation?(nil)
            onPointing?(.success(nil))
        }
    }

    private var target: Target { Target(shown: shown, device: (device ?? renderer?.device).map(ObjectIdentifier.init), configuration: configuration) }
    private var current: SurfacePresentation<Shown>? { mounted == target ? displayed : nil }
    private var tap: Request? { onSelection != nil && tapped?.reach == reach && tapped?.display == current ? tapped : nil }
    private var hover: Request? { onPointing == nil ? nil : pointed.flatMap { place in current.map { display in Request(display: display, place: place, reach: reach) } } }
    private var content: MetalSurfaceContent<Shown> { MetalSurfaceContent(state: shown, program: Self.program, cadence: .demand, device: device) }

    private func query(_ request: Request?, current: @autoclosure () -> Request?, receive: ((Result<ChartHit?, RenderingError>) -> Void)?) async {
        switch request {
        case let request? where !Task.isCancelled && request == current():
            let sample = request.display
            let source = renderer.flatMap { renderer in renderer.device === sample.device ? renderer : nil }
            let result = await Result { () async throws(RenderingError) in
                try await sample.state.frame.hit(
                    at: request.place, of: sample.state.layers, size: sample.frame.bounds.size, reach: request.reach, raster: sample.frame.raster, in: sample.context,
                    on: source.orShared(for: sample.device))
            }
            (Task.isCancelled || request != current() ? nil : receive)?(result)
        case .some, nil: ()
        }
    }

    private func report(_ status: MetalSurfaceStatus) {
        switch status.error {
        case let error? where mounted == target:
            (displayed, tapped) = (nil, nil)
            onPresentation?(.failure(error))
            onPointing?(.success(nil))
        case .some, nil: ()
        }
    }

    private func follow(_ pointer: PointerSample) {
        switch mounted {
        case target?:
            pointed = pointer.isInside ? pointer.location : nil
            (pointer.isInside ? nil : onPointing)?(.success(nil))
        case .some, nil: ()
        }
    }

    private func present(_ latest: SurfacePresentation<Shown>?) {
        switch latest {
        case _ where mounted != target: ()
        case let sample? where sample.presented != nil && !sample.frame.bounds.isEmpty && sample.state == shown && target.device.map({ $0 == ObjectIdentifier(sample.device) }) != false:
            (displayed, tapped) = (sample, nil)
            onPresentation?(.success(()))
        case nil where displayed != nil:
            (displayed, tapped) = (nil, nil)
            onPresentation?(nil)
            onPointing?(.success(nil))
        case .some, nil: ()
        }
    }
}

extension PlotArea: nonisolated Ranged { public nonisolated func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { shown.frame.refusals(of: shown.layers, in: frame) } }
