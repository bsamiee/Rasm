internal import EffectsLayout
public import Foundation
public import Interface
public import Observation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct EffectPowerSnapshot: Equatable, Hashable, Sendable {
    public let thermalState: ProcessInfo.ThermalState
    public let isLowPowerModeEnabled: Bool

    public init(thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState, isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled) {
        self.thermalState = thermalState
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
    }

    public static var current: Self { Self() }
}

public struct EffectFrameDemand: Equatable, Hashable, Sendable {
    public var renderActivity: RenderActivity
    public var isVisible: Bool
    public var windowVisibility: WindowVisibility?
    public var scenePhase: ScenePhase
    public var cadence: EffectPass.Cadence
    public var preferredFrameRate: Int?
    public var motionPolicy: MotionPolicy
    public var reduceTransparency: Bool
    public var reducedResourceUsage: Bool
    public var capabilities: SurfaceCapabilities?
    public var requiresInteractiveMetal: Bool

    public init(
        renderActivity: RenderActivity = .active, isVisible: Bool = true, windowVisibility: WindowVisibility? = nil, scenePhase: ScenePhase = .active, cadence: EffectPass.Cadence = .display,
        preferredFrameRate: Int? = nil, motionPolicy: MotionPolicy = .system, reduceTransparency: Bool = false, reducedResourceUsage: Bool = false, capabilities: SurfaceCapabilities? = nil,
        requiresInteractiveMetal: Bool = false
    ) {
        self.renderActivity = renderActivity
        self.isVisible = isVisible
        self.windowVisibility = windowVisibility
        self.scenePhase = scenePhase
        self.cadence = cadence
        self.preferredFrameRate = preferredFrameRate.flatMap { hz in hz > 0 ? hz : nil }
        self.motionPolicy = motionPolicy
        self.reduceTransparency = reduceTransparency
        self.reducedResourceUsage = reducedResourceUsage
        self.capabilities = capabilities
        self.requiresInteractiveMetal = requiresInteractiveMetal
    }

    public var isEffectivelyVisible: Bool { isVisible && (windowVisibility?.isEffectivelyVisible ?? true) }
}

public struct EffectBudget: Hashable, Sendable {
    public private(set) var activity: RenderActivity
    public let permitsShaders: Bool
    public let maxBlurTaps: Int
    public let sampleScale: Double
    public let transitionDuration: TimeInterval
    public let prefersTransitionCrossfade: Bool

    public var isPaused: Bool { activity.isPaused }

    public init(
        activity: RenderActivity = .active, permitsShaders: Bool = true, maxBlurTaps: Int = 12, sampleScale: Double = 1, transitionDuration: TimeInterval = 0.28,
        prefersTransitionCrossfade: Bool = false
    ) {
        self.activity = activity
        self.permitsShaders = permitsShaders
        self.maxBlurTaps = min(max(0, maxBlurTaps), Int(shader_blur_tap_limit))
        self.sampleScale = sampleScale.isFinite ? min(max(0, sampleScale), 1) : 0
        self.transitionDuration = transitionDuration.isFinite ? max(0, transitionDuration) : 0
        self.prefersTransitionCrossfade = !permitsShaders || prefersTransitionCrossfade
    }

    public static let full = Self()
    public static let balanced = Self(activity: .throttled(hz: 60), maxBlurTaps: 6, sampleScale: 0.75, transitionDuration: 0.22)
    public static let paused = Self(activity: .paused, maxBlurTaps: 6, sampleScale: 0.75, transitionDuration: MotionScale.reducedDuration)
    public static let reduced = Self(activity: .paused, maxBlurTaps: 4, sampleScale: 0.5, transitionDuration: MotionScale.reducedDuration, prefersTransitionCrossfade: true)
    public static let still = Self(activity: .paused, maxBlurTaps: 6, sampleScale: 0.75, transitionDuration: 0, prefersTransitionCrossfade: true)
    public static let minimal = Self(activity: .paused, permitsShaders: false, maxBlurTaps: 0, sampleScale: 0, transitionDuration: 0)

    public func with(activity: RenderActivity) -> Self {
        var copy = self
        copy.activity = activity
        return copy
    }

    public struct Configuration: Equatable, Hashable, Sendable {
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

        public static let standard = Self()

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

    public static func resolve(
        renderActivity: RenderActivity = .active, motionPolicy: MotionPolicy = .system, thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled, reducedResourceUsage: Bool = false, configuration: Configuration = .standard
    ) -> Self {
        let base =
            switch (motionPolicy, thermalState, renderActivity, lowPowerMode, reducedResourceUsage) {
            case (_, .critical, _, _, _): configuration.minimal
            case (.disabled, _, _, _, _): configuration.still
            case (.reduced, _, _, _, _), (_, .serious, _, _, _): configuration.reduced
            case (_, _, .paused, _, _): configuration.paused
            case (_, .fair, _, _, _), (_, _, .throttled, _, _), (_, _, _, true, _), (_, _, _, _, true): configuration.balanced
            case (.system, .nominal, .active, false, false): configuration.full
            @unknown default: configuration.balanced
            }
        return base.with(activity: base.activity.merged(with: renderActivity))
    }

    public static func resolve(demand: EffectFrameDemand, power: EffectPowerSnapshot = .current, configuration: Configuration = .standard) -> Self {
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
        let resolved =
            metalUnavailable
            ? configuration.minimal
            : resolve(
                renderActivity: effectiveActivity, motionPolicy: demand.motionPolicy, thermalState: power.thermalState, lowPowerMode: power.isLowPowerModeEnabled,
                reducedResourceUsage: demand.reducedResourceUsage, configuration: configuration)
        let displayHz = configuration.respectsRendererCapabilities ? demand.capabilities?.display.maximumFramesPerSecond : nil
        let ceilingHz = [demand.preferredFrameRate, configuration.preferredMaximumFrameRate, displayHz].compactMap { hz in hz.flatMap { $0 > 0 ? $0 : nil } }.min()
        return ceilingHz.map { resolved.with(activity: resolved.activity.merged(with: .throttled(hz: $0))) } ?? resolved
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class EffectEnvironmentMonitor {
    public static let shared = EffectEnvironmentMonitor()

    public private(set) var thermalState: ProcessInfo.ThermalState
    public private(set) var isLowPowerModeEnabled: Bool
    public var activityOverride: RenderActivity?

    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []

    public var power: EffectPowerSnapshot { EffectPowerSnapshot(thermalState: thermalState, isLowPowerModeEnabled: isLowPowerModeEnabled) }

    public init(
        observingSystem: Bool = true, thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled, activityOverride: RenderActivity? = nil
    ) {
        self.thermalState = thermalState
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.activityOverride = activityOverride
        observers =
            observingSystem
            ? [
                NotificationCenter.default.addObserver(for: ProcessInfo.PowerStateDidChangeMessage.self) { [weak self] _ in await self?.refresh() },
                NotificationCenter.default.addObserver(for: ProcessInfo.ThermalStateDidChangeMessage.self) { [weak self] _ in await self?.refresh() }
            ]
            : []
    }

    isolated deinit { observers = [] }

    public func refresh() {
        let nextThermal = ProcessInfo.processInfo.thermalState
        let nextLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        switch thermalState == nextThermal {
        case true: ()
        case false: thermalState = nextThermal
        }
        switch isLowPowerModeEnabled == nextLowPower {
        case true: ()
        case false: isLowPowerModeEnabled = nextLowPower
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var effectBudgets: EffectBudget.Configuration = .standard
    @Entry public var effectEnvironmentMonitor: EffectEnvironmentMonitor?
}

private struct EffectHostingScopeModifier: ViewModifier {
    let budgets: EffectBudget.Configuration?
    let activityOverride: RenderActivity?
    @State private var monitor = EffectEnvironmentMonitor()

    func body(content: Content) -> some View {
        let scoped = content.environment(\.effectEnvironmentMonitor, monitor).onChange(of: activityOverride, initial: true) { _, next in monitor.activityOverride = next }
        switch budgets {
        case let configuration?: scoped.environment(\.effectBudgets, configuration)
        case nil: scoped
        }
    }
}

extension View {
    public func effectEnvironmentMonitor(_ monitor: EffectEnvironmentMonitor) -> some View { environment(\.effectEnvironmentMonitor, monitor) }

    public func effectHostingScope(budgets: EffectBudget.Configuration? = nil, activityOverride: RenderActivity? = nil) -> some View {
        modifier(EffectHostingScopeModifier(budgets: budgets, activityOverride: activityOverride))
    }
}

struct EffectPolicy: DynamicProperty {
    @Environment(\.renderActivity) var activity
    @Environment(\.motionPolicy) var motion
    @Environment(\.systemPrefersReducedResourceUsage) private var reducedUsage
    @Environment(\.effectBudgets) private var budgets
    @Environment(\.effectEnvironmentMonitor) private var injectedMonitor
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @MainActor var monitor: EffectEnvironmentMonitor { injectedMonitor ?? .shared }

    @MainActor var windowVisibility: WindowVisibility? { windowObserver?.visibility }

    @MainActor var isWindowVisible: Bool { windowVisibility?.isEffectivelyVisible ?? true }

    @MainActor var effectiveActivity: RenderActivity { monitor.activityOverride.map { activity.merged(with: $0) } ?? activity }

    @MainActor var budget: EffectBudget { budget() }

    @MainActor func budget(
        isVisible: Bool = true, cadence: EffectPass.Cadence = .display, preferredFrameRate: Int? = nil, capabilities: SurfaceCapabilities? = nil, requiresInteractiveMetal: Bool = false
    ) -> EffectBudget {
        EffectBudget.resolve(
            demand: EffectFrameDemand(
                renderActivity: effectiveActivity, isVisible: isVisible, windowVisibility: windowVisibility, scenePhase: scenePhase, cadence: cadence, preferredFrameRate: preferredFrameRate,
                motionPolicy: motion, reduceTransparency: reduceTransparency, reducedResourceUsage: reducedUsage, capabilities: capabilities, requiresInteractiveMetal: requiresInteractiveMetal),
            power: monitor.power, configuration: budgets)
    }
}
