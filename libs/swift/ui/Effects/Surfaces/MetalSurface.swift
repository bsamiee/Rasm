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
}

public enum MetalSurfaceInvalidation: Equatable, Hashable, Sendable {
    case update
    case change(revision: UInt64 = 0)
}

public struct SurfaceDrawing<State: Sendable>: Sendable {
    public let drawable: any CAMetalDrawable
    public let target: any MTLTexture
    public let state: State
    public let frame: EffectFrame
    public let session: ComputeEffectSession
    let label: String

    public var textures: EffectTextures { EffectTextures(destination: target, session: session) }
}

public struct MetalSurfaceProgram<State: Equatable & Sendable>: Sendable {
    let bundle: ShaderBundle?
    let execution: MetalSurfaceExecutionPolicy?
    let make: @Sendable (Frame, SurfaceDrawing<State>) throws(RenderingError) -> [Pass]

    public static func encoder(_ encode: @escaping @MainActor @Sendable (inout PassGraph, SurfaceDrawing<State>) throws(RenderingError) -> Void) -> Self {
        Self(bundle: nil, execution: nil) { _, drawing in
            [
                .recorded(drawing.label, filling: drawing.target) { graph throws(RenderingError) in
                    let result: Result<Void, RenderingError> = MainActor.assumeIsolated { Result { () throws(RenderingError) in try encode(&graph, drawing) } }
                    try result.get()
                }
            ]
        }
    }

    public static func encoder(on execution: MetalSurfaceExecutionPolicy, _ encode: @escaping @Sendable (inout PassGraph, SurfaceDrawing<State>) throws(RenderingError) -> Void) -> Self {
        passes(on: execution) { _, drawing in [.recorded(drawing.label, filling: drawing.target) { graph throws(RenderingError) in try encode(&graph, drawing) }] }
    }

    public static func passes(bundle: ShaderBundle? = nil, _ make: @escaping @MainActor @Sendable (Frame, SurfaceDrawing<State>) throws(RenderingError) -> [Pass]) -> Self {
        Self(bundle: bundle, execution: nil) { frame, drawing throws(RenderingError) in
            let result: Result<[Pass], RenderingError> = MainActor.assumeIsolated { Result { () throws(RenderingError) in try make(frame, drawing) } }
            return try result.get()
        }
    }

    public static func passes(
        bundle: ShaderBundle? = nil, on execution: MetalSurfaceExecutionPolicy, _ make: @escaping @Sendable (Frame, SurfaceDrawing<State>) throws(RenderingError) -> [Pass]
    ) -> Self { Self(bundle: bundle, execution: execution, make: make) }
}

@MemberwiseInit(.public) public struct MetalSurfaceContent<State: Equatable & Sendable>: Sendable {
    public var state: State
    public var program: MetalSurfaceProgram<State>
    public var cadence: EffectPass.Cadence = .display
    public var invalidation: MetalSurfaceInvalidation = .change()
    public var device: (any MTLDevice)? = nil
    public var renderer: Renderer? = nil

    func change(after previous: Self) -> SurfaceDemand.Change {
        let isAnother: Bool = state != previous.state || invalidation != previous.invalidation
        return program.bundle != previous.program.bundle ? .program : isAnother ? .value : invalidation == .update ? .look : .unchanged
    }
}

extension MetalSurfaceContent where State == EmptySurfaceState {
    public init(
        program: MetalSurfaceProgram<State>, cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update, device: (any MTLDevice)? = nil, renderer: Renderer? = nil
    ) { self.init(state: EmptySurfaceState(), program: program, cadence: cadence, invalidation: invalidation, device: device, renderer: renderer) }
}

public struct EmptySurfaceState: Equatable, Hashable, Sendable { public init() {} }

@MemberwiseInit(.public) public struct SurfacePresentation<State: Sendable>: Sendable {
    public let state: State
    public let device: any MTLDevice
    public let frame: EffectFrame
    public let target: TimeInterval
    public let presented: TimeInterval?
    @Init(.public) public internal(set) var gpu: Duration? = nil

    public var context: EffectContext { frame.context }
    public var time: Double { context.time }

    public func map<Output: Sendable>(_ transform: (State) -> Output) -> SurfacePresentation<Output> {
        SurfacePresentation<Output>(state: transform(state), device: device, frame: frame, target: target, presented: presented, gpu: gpu)
    }
}

extension SurfacePresentation: Equatable where State: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device === rhs.device && lhs.frame == rhs.frame && lhs.target == rhs.target && lhs.presented == rhs.presented && lhs.gpu == rhs.gpu && lhs.state == rhs.state
    }
}

public struct MetalSurface<State: Equatable & Sendable>: View {
    @SwiftUI.State private var isInView = true

    private var host: MetalSurfaceHost<State>

    public init(
        _ content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), colors: [EffectColor] = [], pipelines: Set<EffectLibrary.Pipeline> = [],
        onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)? = nil, onStatusChange: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)? = nil
    ) { host = MetalSurfaceHost(content: content, configuration: configuration, colors: colors, pipelines: pipelines, onPresentation: onPresentation, statusHandler: onStatusChange) }

    init(_ content: MetalSurfaceContent<State>, configuration: MetalSurfaceConfiguration, pipelines: Set<EffectLibrary.Pipeline>, in context: EffectContext, by clock: EffectClock) {
        host = MetalSurfaceHost(content: content, configuration: configuration, colors: [], pipelines: pipelines, given: (context: context, clock: clock))
    }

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
        when predicate: @escaping @Sendable (MetalSurfaceStatus) -> Bool = { status in status.error != nil }, @ContentBuilder _ content: @escaping (MetalSurfaceStatus) -> Fallback
    ) -> some View { MetalSurfaceFallback(surface: self, isShown: predicate, content: content) }
}

extension MetalSurface where State == EmptySurfaceState {
    public init(
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update,
        pipelines: Set<EffectLibrary.Pipeline> = [], encoder: @escaping @MainActor @Sendable (inout PassGraph, SurfaceDrawing<State>) throws(RenderingError) -> Void
    ) { self.init(MetalSurfaceContent(program: .encoder(encoder), cadence: cadence, invalidation: invalidation), configuration: configuration, pipelines: pipelines) }

    public init(
        bundle: ShaderBundle? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update,
        @ListBuilder<Pass> passes: @escaping @MainActor @Sendable (Frame, SurfaceDrawing<State>) throws(RenderingError) -> [Pass]
    ) { self.init(MetalSurfaceContent(program: .passes(bundle: bundle, passes), cadence: cadence, invalidation: invalidation), configuration: configuration) }
}

private struct MetalSurfaceFallback<State: Equatable & Sendable, Fallback: View>: View {
    @SwiftUI.State private var status: MetalSurfaceStatus = .idle

    let surface: MetalSurface<State>
    let isShown: @Sendable (MetalSurfaceStatus) -> Bool
    let content: (MetalSurfaceStatus) -> Fallback

    var body: some View {
        ZStack {
            surface.onStatusChange { next in status = next }
            isShown(status) ? content(status) : nil
        }
    }
}

private struct MetalSurfaceHost<State: Equatable & Sendable>: NSViewRepresentable {
    var policy = EffectPolicy()

    @Environment(\.showsSurfaces) private var showsSurfaces

    let content: MetalSurfaceContent<State>
    let configuration: MetalSurfaceConfiguration
    let colors: [EffectColor]
    let pipelines: Set<EffectLibrary.Pipeline>
    var given: (context: EffectContext, clock: EffectClock)? = nil
    var onPresentation: (@MainActor @Sendable (SurfacePresentation<State>?) -> Void)? = nil
    var statusHandler: (@MainActor @Sendable (MetalSurfaceStatus) -> Void)? = nil

    func makeNSView(context _: Context) -> MetalSurfaceView<State> { MetalSurfaceView(content: content, configuration: configuration, pipelines: pipelines) }

    func updateNSView(_ view: MetalSurfaceView<State>, context: Context) {
        let environment = context.environment
        var drawing = content
        drawing.renderer = content.renderer ?? environment.effectRenderer.flatMap { renderer in content.device == nil || content.device === renderer.device ? renderer : nil }
        var settings = configuration
        settings.dynamicRangePreference =
            switch (environment.allowedDynamicRange, configuration.dynamicRangePreference) {
            case (.standard?, _), (_, .standard?): .standard
            case (.constrainedHigh?, _): .constrainedHigh
            default: configuration.dynamicRangePreference
            }
        let isVisible = showsSurfaces && policy.isWindowVisible && policy.scenePhase != .background
        let (activity, budget) = policy.resolution(isVisible: isVisible)
        view.isInView = isVisible
        view.clock = policy.heldTime.map { time in EffectClock().holding(time) } ?? given?.clock
        view.follow(environment.surfaceFrame)
        view.onPresentation = onPresentation
        view.onStatusChange = { [statusHandler, failures = environment.effectFailures] status in
            failures?.found([status.error].compactMap(\.self))
            statusHandler?(status)
        }
        view.update(
            content: drawing, configuration: settings, context: given?.context ?? EffectContext(environment: environment, colors: colors), budget: budget, renderActivity: activity,
            pipelines: pipelines)
    }

    static func dismantleNSView(_ view: MetalSurfaceView<State>, coordinator _: ()) { view.tearDown() }
}

@MemberwiseInit(.public) public struct SurfaceFrame: Sendable {
    public let owner: any AnyObject & Sendable
    public let leads: @MainActor (Bool) -> Void
    public let present: @MainActor () -> Void
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var surfaceFrame: SurfaceFrame? }
