internal import Algorithms
public import Foundation
public import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct EffectFrameDemand: Equatable, Hashable, Sendable {
    public var renderActivity: RenderActivity
    public var isVisible: Bool
    public var windowVisibility: WindowVisibility?
    public var scenePhase: ScenePhase
    public var preferredFrameRate: Int?
    public var motionPolicy: Motion.Policy
    public var load: PowerMonitor.Load
    public var capabilities: SurfaceCapabilities?
    public var requiresInteractiveMetal: Bool

    public init(
        renderActivity: RenderActivity = .active, isVisible: Bool = true, windowVisibility: WindowVisibility? = nil, scenePhase: ScenePhase = .active, preferredFrameRate: Int? = nil,
        motionPolicy: Motion.Policy = .system, load: PowerMonitor.Load = .nominal, capabilities: SurfaceCapabilities? = nil, requiresInteractiveMetal: Bool = false
    ) {
        self.renderActivity = renderActivity
        self.isVisible = isVisible
        self.windowVisibility = windowVisibility
        self.scenePhase = scenePhase
        self.preferredFrameRate = preferredFrameRate.flatMap { hz in hz > 0 ? hz : nil }
        self.motionPolicy = motionPolicy
        self.load = load
        self.capabilities = capabilities
        self.requiresInteractiveMetal = requiresInteractiveMetal
    }

    public var isEffectivelyVisible: Bool { isVisible && (windowVisibility?.isEffectivelyVisible ?? true) }
}

public struct EffectBudget: Hashable, Sendable {
    public struct Configuration: Equatable, Hashable, Sendable {
        public static let standard = Self()

        public var full: EffectBudget
        public var balanced: EffectBudget
        public var paused: EffectBudget
        public var reduced: EffectBudget
        public var still: EffectBudget
        public var minimal: EffectBudget
        public var occludedActivity: RenderActivity
        public var backgroundSceneActivity: RenderActivity
        public var inactiveSceneActivity: RenderActivity
        public var preferredMaximumFrameRate: Int?
        public var respectsRendererCapabilities: Bool

        public init(
            full: EffectBudget = .full, balanced: EffectBudget = .balanced, paused: EffectBudget = .paused, reduced: EffectBudget = .reduced, still: EffectBudget = .still,
            minimal: EffectBudget = .minimal, occludedActivity: RenderActivity = .paused, backgroundSceneActivity: RenderActivity = .paused, inactiveSceneActivity: RenderActivity = .active,
            preferredMaximumFrameRate: Int? = nil, respectsRendererCapabilities: Bool = true
        ) {
            self.full = full
            self.balanced = balanced
            self.paused = paused
            self.reduced = reduced
            self.still = still
            self.minimal = minimal
            self.occludedActivity = occludedActivity
            self.backgroundSceneActivity = backgroundSceneActivity
            self.inactiveSceneActivity = inactiveSceneActivity
            self.preferredMaximumFrameRate = preferredMaximumFrameRate.flatMap { hz in hz > 0 ? hz : nil }
            self.respectsRendererCapabilities = respectsRendererCapabilities
        }
    }

    public static let readsPerPixel = 8...256

    public static let full = Self()
    public static let balanced = Self(activity: .throttled(hz: 60), readsPerFrame: 31_000_000, sampleScale: 0.75, transitionDuration: 0.22)
    public static let paused = Self(activity: .paused, readsPerFrame: 62_000_000, sampleScale: 0.75, transitionDuration: Motion().reducedDuration)
    public static let reduced = Self(activity: .paused, readsPerFrame: 20_000_000, sampleScale: 0.5, transitionDuration: Motion().reducedDuration, prefersTransitionCrossfade: true)
    public static let still = Self(activity: .paused, readsPerFrame: 62_000_000, sampleScale: 0.75, transitionDuration: 0, prefersTransitionCrossfade: true)
    public static let minimal = Self(activity: .paused, permitsShaders: false, readsPerFrame: 0, sampleScale: 0, transitionDuration: 0)

    public private(set) var activity: RenderActivity
    public let permitsShaders: Bool
    public let readsPerFrame: Int
    public let sampleScale: Double
    public let transitionDuration: TimeInterval
    public let prefersTransitionCrossfade: Bool

    public init(
        activity: RenderActivity = .active, permitsShaders: Bool = true, readsPerFrame: Int = 62_000_000, sampleScale: Double = 1, transitionDuration: TimeInterval = 0.28,
        prefersTransitionCrossfade: Bool = false
    ) {
        self.activity = activity
        self.permitsShaders = permitsShaders
        self.readsPerFrame = max(0, readsPerFrame)
        self.sampleScale = sampleScale.isFinite ? min(max(0, sampleScale), 1) : 0
        self.transitionDuration = transitionDuration.isFinite ? max(0, transitionDuration) : 0
        self.prefersTransitionCrossfade = !permitsShaders || prefersTransitionCrossfade
    }

    public var isPaused: Bool { activity.isPaused }

    public func with(activity: RenderActivity) -> Self {
        var copy = self
        copy.activity = activity
        return copy
    }

    public static func resolve(activity: RenderActivity = .active, motionPolicy: Motion.Policy = .system, load: PowerMonitor.Load = .nominal, configuration: Configuration = .standard) -> Self {
        let base =
            switch (motionPolicy, load, activity) {
            case (_, .critical, _): configuration.minimal
            case (.disabled, _, _): configuration.still
            case (.reduced, _, _), (_, .hot, _): configuration.reduced
            case (_, _, .paused): configuration.paused
            case (_, .saving, _), (_, _, .throttled): configuration.balanced
            case (.system, .nominal, .active): configuration.full
            }
        return base.with(activity: base.activity.merged(with: activity))
    }

    public static func resolve(demand: EffectFrameDemand, configuration: Configuration = .standard) -> Self {
        let visibilityActivity: RenderActivity =
            switch (demand.isEffectivelyVisible, demand.scenePhase) {
            case (false, _): configuration.occludedActivity
            case (true, .background): configuration.backgroundSceneActivity
            case (true, .inactive): configuration.inactiveSceneActivity
            case (true, .active): .active
            @unknown default: .active
            }
        let metalUnavailable = configuration.respectsRendererCapabilities && demand.requiresInteractiveMetal && demand.capabilities?.supportsInteractiveMetalSurface == false
        let effectiveActivity = demand.renderActivity.merged(with: visibilityActivity)
        let resolved = metalUnavailable ? configuration.minimal : resolve(activity: effectiveActivity, motionPolicy: demand.motionPolicy, load: demand.load, configuration: configuration)
        let displayHz = configuration.respectsRendererCapabilities ? demand.capabilities?.display.maximumFramesPerSecond : nil
        let ceilingHz = [demand.preferredFrameRate, configuration.preferredMaximumFrameRate, displayHz].compacted().lazy.filter { $0 > 0 }.min()
        return ceilingHz.map { resolved.with(activity: resolved.activity.merged(with: .throttled(hz: $0))) } ?? resolved
    }
}

struct EffectPolicy: DynamicProperty {
    @Environment(\.renderActivity) var activity
    @Environment(\.motionPolicy) var motion
    @Environment(\.systemPrefersReducedResourceUsage) private var prefersReducedUsage
    @Environment(\.renderActivityPolicy) private var activityPolicy
    @Environment(\.powerMonitor) private var powerMonitor
    @Environment(\.effectBudgets) private var budgets
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.effectTime) var heldTime

    @MainActor private var load: PowerMonitor.Load { (powerMonitor ?? PowerMonitor.shared).load(prefersReducedUsage: prefersReducedUsage) }

    @MainActor var windowVisibility: WindowVisibility? { windowObserver?.visibility }

    @MainActor var isWindowVisible: Bool { windowVisibility?.isEffectivelyVisible ?? true }

    @MainActor var effectiveActivity: RenderActivity { activity.merged(with: activityPolicy.activity(under: load)) }

    @MainActor var headroom: Float { Float(windowObserver?.screenHeadroom ?? 1) }

    @MainActor var budget: EffectBudget { budget() }

    @MainActor func budget(isVisible: Bool = true, preferredFrameRate: Int? = nil, capabilities: SurfaceCapabilities? = nil, requiresInteractiveMetal: Bool = false) -> EffectBudget {
        let resolved = EffectBudget.resolve(
            demand: EffectFrameDemand(
                renderActivity: effectiveActivity, isVisible: isVisible, windowVisibility: windowVisibility, scenePhase: scenePhase, preferredFrameRate: preferredFrameRate, motionPolicy: motion,
                load: load, capabilities: capabilities, requiresInteractiveMetal: requiresInteractiveMetal), configuration: budgets)
        return heldTime == nil ? resolved : resolved.with(activity: .paused)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var effectBudgets: EffectBudget.Configuration = .standard
    @Entry public var effectTime: Double?
    @Entry public var showsSurfaces = true
}
