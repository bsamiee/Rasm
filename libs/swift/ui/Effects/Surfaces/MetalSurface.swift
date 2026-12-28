public import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency public import QuartzCore
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MetalSurfaceExecutionPolicy: Equatable, Hashable, Sendable {
    case sharedRunLoop(maxTicksPerTurn: Int = 4)
    case dedicatedThread(stackSize: Int = MetalSurfaceExecutionPolicy.defaultStackSize)

    public static let defaultStackSize = 8 * 1024 * 1024
    public static let minimumStackSize = 512 * 1024

    var maxTicksPerTurn: Int {
        switch self {
        case .sharedRunLoop(let limit): limit
        case .dedicatedThread: Int.max
        }
    }

    @MainActor func displayLinkLoop() -> DisplayLinkLoop {
        switch self {
        case .sharedRunLoop: .shared
        case .dedicatedThread(let stackSize): DisplayLinkLoop(stackSize: max(Self.minimumStackSize, stackSize))
        }
    }
}

public enum MetalSurfaceInvalidation: Equatable, Hashable, Sendable {
    case update
    case change(revision: UInt64 = 0)
}

public enum MetalSurfaceProgram<State: Equatable & Sendable>: Sendable {
    public enum Main: Sendable {
        case encoder(@MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(RenderingError) -> Void)
        case session(@MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
        case passes(bundle: ShaderBundle? = nil, @MainActor @Sendable (Frame, State, EffectContext, EffectBudget) throws(RenderingError) -> [Pass])
    }

    public enum Background: Sendable {
        case encoder(@Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget) throws(RenderingError) -> Void)
        case session(@Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, State, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void)
        case passes(bundle: ShaderBundle? = nil, @Sendable (Frame, State, EffectContext, EffectBudget) throws(RenderingError) -> [Pass])
    }

    enum Form: Equatable, Sendable {
        case encoder
        case session
        case passes
    }

    case main(Main)
    case background(Background, on: MetalSurfaceExecutionPolicy = .sharedRunLoop())

    var form: Form {
        switch self {
        case .main(.encoder), .background(.encoder, _): .encoder
        case .main(.session), .background(.session, _): .session
        case .main(.passes), .background(.passes, _): .passes
        }
    }

    var bundle: ShaderBundle? {
        switch self {
        case .main(.passes(let bundle, _)), .background(.passes(let bundle, _), _): bundle
        case .main, .background: nil
        }
    }

    var execution: MetalSurfaceExecutionPolicy? {
        switch self {
        case .main: nil
        case .background(_, let execution): execution
        }
    }

    var unisolated: Background {
        switch self {
        case .main(.encoder(let encode)): .encoder(unsafe Self.free(encode))
        case .main(.session(let encode)): .session(unsafe Self.free(encode))
        case .main(.passes(let bundle, let make)): .passes(bundle: bundle, unsafe Self.free(make))
        case .background(let program, _): program
        }
    }

    @unsafe private static func free<Isolated, Free>(_ closure: Isolated) -> Free { unsafe unsafeBitCast(closure, to: Free.self) }

    func isScheduled(like other: Self) -> Bool { form == other.form && execution == other.execution }
}

@MemberwiseInit(.public) public struct MetalSurfaceContent<State: Equatable & Sendable>: Sendable {
    public var state: State
    public var program: MetalSurfaceProgram<State>
    public var cadence: EffectPass.Cadence = .display
    public var invalidation: MetalSurfaceInvalidation = .change()
    public var device: (any MTLDevice)? = nil

    func redraws(after previous: Self) -> Bool {
        device !== previous.device || invalidation == .update || invalidation != previous.invalidation || program.bundle != previous.program.bundle || state != previous.state
    }
}

extension MetalSurfaceContent where State == EmptySurfaceState {
    public init(program: MetalSurfaceProgram<State>, cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update) {
        self.init(state: EmptySurfaceState(), program: program, cadence: cadence, invalidation: invalidation)
    }
}

public struct EmptySurfaceState: Equatable, Hashable, Sendable { public init() {} }

@MemberwiseInit(.public) public struct SurfacePresentation<State: Sendable>: Sendable {
    public let state: State
    public let time: Double
    public let target: TimeInterval
    public let presented: TimeInterval?
    public let gpu: Duration?
}

public struct MetalSurface<State: Equatable & Sendable>: View {
    @SwiftUI.State private var isInView = true
    private var host: MetalSurfaceHost<State>

    public init(
        _ content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), colors: [Color] = [], pipelines: Set<EffectLibrary.Pipeline> = [],
        onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)? = nil, onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)? = nil
    ) { host = MetalSurfaceHost(content: content, configuration: configuration, colors: colors, pipelines: pipelines, onPresentation: onPresentation, statusHandler: onStatusChange) }

    public var body: some View {
        host.transformEnvironment(\.showsSurfaces) { shows in shows = shows && isInView }.onGeometryChange(for: Bool.self) { proxy in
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
            case .faulted, .unavailable: true
            case .idle, .preparing, .active, .paused: false
            }
        }, @ContentBuilder _ content: @escaping (MetalSurfaceStatus) -> Fallback
    ) -> some View { MetalSurfaceFallbackView(surface: self, showsFallback: predicate, fallback: content) }
}

extension MetalSurface where State == EmptySurfaceState {
    public init(
        bundle: ShaderBundle? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update,
        @ListBuilder<Pass> passes: @escaping @MainActor @Sendable (Frame) throws(RenderingError) -> [Pass]
    ) {
        let program: MetalSurfaceProgram<State> = .main(.passes(bundle: bundle) { frame, _, _, _ throws(RenderingError) in try passes(frame) })
        self.init(MetalSurfaceContent(program: program, cadence: cadence, invalidation: invalidation), configuration: configuration)
    }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update,
        pipelines: Set<EffectLibrary.Pipeline> = [],
        encoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget) throws(RenderingError) -> Void
    ) {
        let program: MetalSurfaceProgram<State> = .main(
            .encoder { graph, drawable, size, time, _, context, budget throws(RenderingError) in try encoder(&graph, drawable, size, time, context, budget) })
        self.init(MetalSurfaceContent(program: program, cadence: cadence, invalidation: invalidation), configuration: configuration, pipelines: pipelines)
    }

    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update,
        pipelines: Set<EffectLibrary.Pipeline> = [],
        sessionEncoder: @escaping @MainActor @Sendable (inout PassGraph, any CAMetalDrawable, CGSize, CFTimeInterval, EffectContext, EffectBudget, ComputeEffectSession) throws(RenderingError) -> Void
    ) {
        let program: MetalSurfaceProgram<State> = .main(
            .session { graph, drawable, size, time, _, context, budget, session throws(RenderingError) in try sessionEncoder(&graph, drawable, size, time, context, budget, session) })
        self.init(MetalSurfaceContent(program: program, cadence: cadence, invalidation: invalidation), configuration: configuration, pipelines: pipelines)
    }
}

private struct MetalSurfaceFallbackView<State: Equatable & Sendable, Fallback: View>: View {
    @SwiftUI.State private var status: MetalSurfaceStatus = .idle
    let surface: MetalSurface<State>
    let showsFallback: @Sendable (MetalSurfaceStatus) -> Bool
    let fallback: (MetalSurfaceStatus) -> Fallback

    var body: some View {
        ZStack {
            surface.onStatusChange { next in status = next }
            MetalSurfaceFallback(status: $status, isShown: showsFallback, content: fallback)
        }
    }
}

private struct MetalSurfaceFallback<Content: View>: View {
    @Binding var status: MetalSurfaceStatus
    let isShown: @Sendable (MetalSurfaceStatus) -> Bool
    let content: (MetalSurfaceStatus) -> Content

    var body: some View { isShown(status) ? content(status) : nil }
}

private struct MetalSurfaceHost<State: Equatable & Sendable>: NSViewRepresentable {
    var policy = EffectPolicy()
    @Environment(\.showsSurfaces) private var showsSurfaces
    let content: MetalSurfaceContent<State>
    let configuration: MetalSurfaceConfiguration
    let colors: [Color]
    let pipelines: Set<EffectLibrary.Pipeline>
    let onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)?
    var statusHandler: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)?

    func makeNSView(context: Context) -> MetalSurfaceView<State> {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, colors: colors)
        let surface = MetalSurfaceView(content: content, configuration: configuration, context: effectContext, budget: policy.budget, renderActivity: policy.effectiveActivity, pipelines: pipelines)
        surface.isInView = showsSurfaces
        surface.heldTime = policy.heldTime
        surface.follow(environment.surfaceFrame)
        surface.onPresentation = onPresentation
        surface.onStatusChange = statusHandler
        surface.emitCurrentStatus()
        return surface
    }

    func updateNSView(_ nsView: MetalSurfaceView<State>, context: Context) {
        let environment = context.environment
        let effectContext = EffectContext(environment: environment, colors: colors)
        nsView.isInView = showsSurfaces
        nsView.heldTime = policy.heldTime
        nsView.follow(environment.surfaceFrame)
        nsView.onPresentation = onPresentation
        nsView.onStatusChange = statusHandler
        nsView.update(content: content, configuration: configuration, context: effectContext, budget: policy.budget, renderActivity: policy.effectiveActivity, pipelines: pipelines)
    }

    static func dismantleNSView(_ nsView: MetalSurfaceView<State>, coordinator _: ()) {
        nsView.follow(nil)
        nsView.tearDown()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MemberwiseInit(.package) package struct SurfaceFrame: Sendable {
    package let leads: @MainActor (Bool) -> Void
    package let present: @MainActor () -> Void
}

extension EnvironmentValues { @Entry package var surfaceFrame: SurfaceFrame? }
