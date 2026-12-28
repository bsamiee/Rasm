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

public struct SurfaceDrawing<State: Sendable>: Sendable {
    public let drawable: any CAMetalDrawable
    public let state: State
    public let frame: EffectFrame
    public let session: ComputeEffectSession

    public var textures: EffectTextures { EffectTextures(destination: drawable.texture, session: session) }
}

public struct MetalSurfaceProgram<State: Equatable & Sendable>: Sendable {
    enum Work: Sendable {
        case encoder(@Sendable (inout PassGraph, SurfaceDrawing<State>) throws(RenderingError) -> Void)
        case passes(bundle: ShaderBundle?, @Sendable (Frame, SurfaceDrawing<State>) throws(RenderingError) -> [Pass])

        var bundle: ShaderBundle? {
            switch self {
            case .encoder: nil
            case .passes(let bundle, _): bundle
            }
        }

        var makesPasses: Bool {
            switch self {
            case .encoder: false
            case .passes: true
            }
        }
    }

    let work: Work
    let execution: MetalSurfaceExecutionPolicy?

    public static func encoder(_ encode: @escaping @MainActor @Sendable (inout PassGraph, SurfaceDrawing<State>) throws(RenderingError) -> Void) -> Self {
        Self(work: .encoder(unsafe free(encode)), execution: nil)
    }

    public static func encoder(on execution: MetalSurfaceExecutionPolicy, _ encode: @escaping @Sendable (inout PassGraph, SurfaceDrawing<State>) throws(RenderingError) -> Void) -> Self {
        Self(work: .encoder(encode), execution: execution)
    }

    public static func passes(bundle: ShaderBundle? = nil, _ make: @escaping @MainActor @Sendable (Frame, SurfaceDrawing<State>) throws(RenderingError) -> [Pass]) -> Self {
        Self(work: .passes(bundle: bundle, unsafe free(make)), execution: nil)
    }

    public static func passes(
        bundle: ShaderBundle? = nil, on execution: MetalSurfaceExecutionPolicy, _ make: @escaping @Sendable (Frame, SurfaceDrawing<State>) throws(RenderingError) -> [Pass]
    ) -> Self { Self(work: .passes(bundle: bundle, make), execution: execution) }

    @unsafe private static func free<Isolated, Free>(_ closure: Isolated) -> Free { unsafe unsafeBitCast(closure, to: Free.self) }

    func isScheduled(like other: Self) -> Bool { work.makesPasses == other.work.makesPasses && execution == other.execution }
}

@MemberwiseInit(.public) public struct MetalSurfaceContent<State: Equatable & Sendable>: Sendable {
    public var state: State
    public var program: MetalSurfaceProgram<State>
    public var cadence: EffectPass.Cadence = .display
    public var invalidation: MetalSurfaceInvalidation = .change()
    public var device: (any MTLDevice)? = nil

    func redraws(after previous: Self) -> Bool {
        device !== previous.device || invalidation == .update || invalidation != previous.invalidation || program.work.bundle != previous.program.work.bundle || state != previous.state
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
        configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update,
        pipelines: Set<EffectLibrary.Pipeline> = [], encoder: @escaping @MainActor @Sendable (inout PassGraph, SurfaceDrawing<State>) throws(RenderingError) -> Void
    ) { self.init(MetalSurfaceContent(program: .encoder(encoder), cadence: cadence, invalidation: invalidation), configuration: configuration, pipelines: pipelines) }

    public init(
        bundle: ShaderBundle? = nil, configuration: MetalSurfaceConfiguration = MetalSurfaceConfiguration(), cadence: EffectPass.Cadence = .display, invalidation: MetalSurfaceInvalidation = .update,
        @ListBuilder<Pass> passes: @escaping @MainActor @Sendable (Frame, SurfaceDrawing<State>) throws(RenderingError) -> [Pass]
    ) { self.init(MetalSurfaceContent(program: .passes(bundle: bundle, passes), cadence: cadence, invalidation: invalidation), configuration: configuration) }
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
