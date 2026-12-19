public import Foundation
internal import Interface
@unsafe @preconcurrency public import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalSurfaceExecutionPolicy: Equatable, Hashable, Sendable {
    public static let defaultStackSize = 8 * 1024 * 1024
    public static let minimumStackSize = 512 * 1024

    case sharedRunLoop(maxTicksPerTurn: Int = 4)
    case dedicatedThread(stackSize: Int = MetalSurfaceExecutionPolicy.defaultStackSize)

    internal var maxTicksPerTurn: Int {
        switch self {
        case .sharedRunLoop(let limit): max(1, limit)
        case .dedicatedThread: Int.max
        }
    }
}

public struct EmptySurfaceState: Equatable, Hashable, Sendable { public init() {} }

public enum MetalSurfaceScheduling<State: Equatable & Sendable>: Sendable {
    case mainDisplayLink(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void)
    case onDemand(encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void)
    case session(
        cadence: EffectPass.Cadence = .display,
        encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
    case statefulSession(
        state: State, cadence: EffectPass.Cadence = .display,
        encoder: @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
    case reflected(bundle: Bundle?, passes: @MainActor @Sendable (Frame) throws(RenderingError) -> [Pass])
    case onDemandPasses(state: State, bundle: Bundle?, revision: UInt64? = nil, passes: @MainActor @Sendable (Frame, State, EffectContext, EffectBudget) throws(RenderingError) -> [Pass])
    case dedicatedThread(
        stackSize: Int = MetalSurfaceExecutionPolicy.defaultStackSize, state: State,
        encoder: @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(RenderingError) -> Void)
    case dedicatedSession(
        stackSize: Int = MetalSurfaceExecutionPolicy.defaultStackSize, state: State, cadence: EffectPass.Cadence = .display,
        encoder: @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
    case dedicatedPasses(
        stackSize: Int = MetalSurfaceExecutionPolicy.defaultStackSize, state: State, bundle: Bundle?, cadence: EffectPass.Cadence = .display, revision: UInt64? = nil,
        passes: @Sendable (Frame, State, EffectContext, EffectBudget) throws(RenderingError) -> [Pass])

    var requestedCadence: EffectPass.Cadence {
        switch self {
        case .onDemand, .onDemandPasses: .demand
        case .session(let cadence, _), .statefulSession(_, let cadence, _), .dedicatedSession(_, _, let cadence, _), .dedicatedPasses(_, _, _, let cadence, _, _): cadence
        case .mainDisplayLink, .reflected, .dedicatedThread: .display
        }
    }

    var isBackground: Bool {
        switch self {
        case .dedicatedThread, .dedicatedSession, .dedicatedPasses: true
        case .mainDisplayLink, .onDemand, .session, .statefulSession, .reflected, .onDemandPasses: false
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct MetalSurface<State: Equatable & Sendable>: View {
    @SwiftUI.State private var isInView = true
    private var host: MetalSurfaceHost<State>

    public init(
        scheduling: MetalSurfaceScheduling<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), authoredColors: Set<Color> = [], pipelines: Set<EffectLibrary.Pipeline> = [],
        onPresentation: (@MainActor @Sendable (State?) -> Void)? = nil, onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)? = nil
    ) {
        host = MetalSurfaceHost(
            configuration: configuration, scheduling: scheduling, authoredColors: authoredColors, pipelines: pipelines, onPresentation: onPresentation, statusHandler: onStatusChange)
    }

    public var body: some View {
        host.renderActivity(isInView ? .active : .paused).onGeometryChange(for: Bool.self) { proxy in
            proxy.bounds(of: .scrollView).map { viewport in viewport.intersects(CGRect(origin: .zero, size: proxy.size)) } ?? true
        } action: { shown in
            isInView = shown
        }
    }

    public func onStatusChange(_ handler: @escaping @MainActor @Sendable (MetalSurfaceStatus) -> Void) -> Self {
        var copy = self
        let previous = host.statusHandler
        copy.host.statusHandler = { status in
            previous?(status)
            handler(status)
        }
        return copy
    }

    public func fallback<Fallback: View>(
        when predicate: @escaping @Sendable (MetalSurfaceStatus) -> Bool = { status in
            switch status {
            case .unavailable: true
            case .idle, .preparing, .active, .paused, .faulted: false
            }
        }, @ViewBuilder _ content: @escaping (MetalSurfaceStatus) -> Fallback
    ) -> some View { MetalSurfaceFallbackView(surface: self, showsFallback: predicate, fallback: content) }
}

private struct MetalSurfaceFallbackView<State: Equatable & Sendable, Fallback: View>: View {
    @SwiftUI.State private var status: MetalSurfaceStatus = .idle
    let surface: MetalSurface<State>
    let showsFallback: @Sendable (MetalSurfaceStatus) -> Bool
    let fallback: (MetalSurfaceStatus) -> Fallback

    var body: some View {
        ZStack {
            surface.onStatusChange { next in status = next }
            showsFallback(status) ? fallback(status) : nil
        }
    }
}

private struct MetalSurfaceHost<State: Equatable & Sendable>: NSViewRepresentable {
    var policy = EffectPolicy()
    let configuration: MetalSurfaceConfiguration
    let scheduling: MetalSurfaceScheduling<State>
    let authoredColors: Set<Color>
    let pipelines: Set<EffectLibrary.Pipeline>
    let onPresentation: (@MainActor @Sendable (State?) -> Void)?
    var statusHandler: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?

    func makeNSView(context: Context) -> MetalSurfaceView<State> {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, authoredColors: authoredColors)
        let budget = policy.budget(isVisible: true, cadence: scheduling.requestedCadence)
        let surface = MetalSurfaceView(scheduling: scheduling, configuration: configuration, context: effectContext, budget: budget, renderActivity: policy.effectiveActivity, pipelines: pipelines)
        surface.onPresentation = onPresentation
        surface.onStatusChange = statusHandler
        surface.emitCurrentStatus()
        return surface
    }

    func updateNSView(_ nsView: MetalSurfaceView<State>, context: Context) {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, authoredColors: authoredColors)
        let budget = policy.budget(isVisible: true, cadence: scheduling.requestedCadence)
        nsView.onPresentation = onPresentation
        nsView.onStatusChange = statusHandler
        nsView.update(configuration: configuration, context: effectContext, budget: budget, renderActivity: policy.effectiveActivity, scheduling: scheduling, pipelines: pipelines)
    }

    static func dismantleNSView(_ nsView: MetalSurfaceView<State>, coordinator _: ()) { nsView.tearDown() }
}

extension MetalSurface where State == EmptySurfaceState {
    public init(
        bundle: Bundle? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), revision: UInt64? = nil,
        @PassBuilder passes: @escaping @MainActor @Sendable (Frame) throws(RenderingError) -> [Pass]
    ) { self.init(scheduling: .reflected(bundle: bundle, passes: passes), configuration: configuration.with { $0.contentRevision = revision ?? $0.contentRevision }) }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [], revision: UInt64? = nil,
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void
    ) {
        let scheduling: MetalSurfaceScheduling<State> =
            switch cadence {
            case .display: .mainDisplayLink(encoder: encoder)
            case .demand: .onDemand(encoder: encoder)
            }
        self.init(scheduling: scheduling, configuration: configuration.with { $0.contentRevision = revision ?? $0.contentRevision }, pipelines: pipelines)
    }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, pipelines: Set<EffectLibrary.Pipeline> = [], revision: UInt64? = nil,
        sessionEncoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void
    ) { self.init(scheduling: .session(cadence: cadence, encoder: sessionEncoder), configuration: configuration.with { $0.contentRevision = revision ?? $0.contentRevision }, pipelines: pipelines) }
}
