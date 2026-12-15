internal import EffectsLayout
public import Foundation
public import Interface
internal import Observation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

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

    public struct Configuration: Equatable, Sendable {
        public var full: EffectBudget
        public var balanced: EffectBudget
        public var paused: EffectBudget
        public var reduced: EffectBudget
        public var still: EffectBudget
        public var minimal: EffectBudget

        public static let standard = Self()

        public init(
            full: EffectBudget = .full, balanced: EffectBudget = .balanced, paused: EffectBudget = .paused, reduced: EffectBudget = .reduced, still: EffectBudget = .still,
            minimal: EffectBudget = .minimal
        ) {
            self.full = full
            self.balanced = balanced
            self.paused = paused
            self.reduced = reduced
            self.still = still
            self.minimal = minimal
        }
    }

    public static func resolve(
        renderActivity: RenderActivity = .active, motionPolicy: MotionPolicy = .system, thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled, reducedResourceUsage: Bool = false, configuration: Configuration = .standard
    ) -> Self {
        var budget =
            switch (motionPolicy, thermalState, renderActivity, lowPowerMode, reducedResourceUsage) {
            case (_, .critical, _, _, _): configuration.minimal
            case (.disabled, _, _, _, _): configuration.still
            case (.reduced, _, _, _, _), (_, .serious, _, _, _): configuration.reduced
            case (_, _, .paused, _, _): configuration.paused
            case (_, .fair, _, _, _), (_, _, .throttled, _, _), (_, _, _, true, _), (_, _, _, _, true): configuration.balanced
            case (.system, .nominal, .active, false, false): configuration.full
            @unknown default: configuration.balanced
            }
        budget.activity = budget.activity.merged(with: renderActivity)
        return budget
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues { @Entry public var effectBudgets: EffectBudget.Configuration = .standard }

struct EffectPolicy: DynamicProperty {
    @Environment(\.renderActivity) var activity
    @Environment(\.motionPolicy) var motion
    @Environment(\.systemPrefersReducedResourceUsage) private var reducedUsage
    @Environment(\.effectBudgets) private var budgets

    @MainActor var budget: EffectBudget {
        let power = EffectPowerState.shared.state
        return .resolve(renderActivity: activity, motionPolicy: motion, thermalState: power.thermal, lowPowerMode: power.lowPower, reducedResourceUsage: reducedUsage, configuration: budgets)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable private final class EffectPowerState {
    static let shared = EffectPowerState()

    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    private(set) var state = (thermal: ProcessInfo.processInfo.thermalState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)

    private init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(for: ProcessInfo.PowerStateDidChangeMessage.self) { [weak self] _ in await self?.refresh() },
            center.addObserver(for: ProcessInfo.ThermalStateDidChangeMessage.self) { [weak self] _ in await self?.refresh() }
        ]
    }

    private func refresh() { state = (ProcessInfo.processInfo.thermalState, ProcessInfo.processInfo.isLowPowerModeEnabled) }
}
