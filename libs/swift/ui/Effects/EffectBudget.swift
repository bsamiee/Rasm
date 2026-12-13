public import Foundation
public import Interface
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

public enum EffectBudget: Hashable, CaseIterable, Sendable {
    public struct Tier: Equatable, Sendable {
        public var effectiveHz: Int?
        public var isPaused: Bool
        public var permitsShaders: Bool
        public var maxBlurTaps: Int
        public var sampleScale: Double
        public var transitionDuration: TimeInterval

        public var frameInterval: TimeInterval? { effectiveHz.flatMap { $0 > 0 ? 1.0 / Double($0) : nil } }

        public init(effectiveHz: Int?, isPaused: Bool, permitsShaders: Bool, maxBlurTaps: Int, sampleScale: Double, transitionDuration: TimeInterval) {
            self.effectiveHz = effectiveHz
            self.isPaused = isPaused
            self.permitsShaders = permitsShaders
            self.maxBlurTaps = max(0, maxBlurTaps)
            self.sampleScale = max(0, sampleScale)
            self.transitionDuration = max(0, transitionDuration)
        }
    }

    public struct Configuration: Equatable, Sendable {
        public var full: Tier
        public var balanced: Tier
        public var paused: Tier
        public var reduced: Tier
        public var still: Tier
        public var minimal: Tier

        public static let standard = Self()

        public init(
            full: Tier = Tier(effectiveHz: nil, isPaused: false, permitsShaders: true, maxBlurTaps: 12, sampleScale: 1.0, transitionDuration: 0.28),
            balanced: Tier = Tier(effectiveHz: 60, isPaused: false, permitsShaders: true, maxBlurTaps: 6, sampleScale: 0.75, transitionDuration: 0.22),
            paused: Tier = Tier(effectiveHz: 0, isPaused: true, permitsShaders: true, maxBlurTaps: 6, sampleScale: 0.75, transitionDuration: MotionScale.reducedDuration),
            reduced: Tier = Tier(effectiveHz: 0, isPaused: true, permitsShaders: true, maxBlurTaps: 4, sampleScale: 0.5, transitionDuration: MotionScale.reducedDuration),
            still: Tier = Tier(effectiveHz: 0, isPaused: true, permitsShaders: true, maxBlurTaps: 6, sampleScale: 0.75, transitionDuration: 0.0),
            minimal: Tier = Tier(effectiveHz: 0, isPaused: true, permitsShaders: false, maxBlurTaps: 0, sampleScale: 0.0, transitionDuration: 0.0)
        ) {
            self.full = full
            self.balanced = balanced
            self.paused = paused
            self.reduced = reduced
            self.still = still
            self.minimal = minimal
        }
    }

    case full
    case balanced
    case paused
    case reduced
    case still
    case minimal

    public func tier(in configuration: Configuration = .standard) -> Tier {
        switch self {
        case .full: configuration.full
        case .balanced: configuration.balanced
        case .paused: configuration.paused
        case .reduced: configuration.reduced
        case .still: configuration.still
        case .minimal: configuration.minimal
        }
    }

    public var effectiveHz: Int? { tier().effectiveHz }

    public var frameInterval: TimeInterval? { tier().frameInterval }

    public var isPaused: Bool { tier().isPaused }

    public var permitsShaders: Bool { tier().permitsShaders }

    public var maxBlurTaps: Int { tier().maxBlurTaps }

    public var sampleScale: Double { tier().sampleScale }

    public var transitionDuration: TimeInterval { tier().transitionDuration }

    // --- [OPERATIONS]

    public static func resolve(
        renderActivity: RenderActivity = .active, motionPolicy: MotionPolicy = .system, thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled, reducedResourceUsage: Bool = false
    ) -> Self {
        switch (motionPolicy, thermalState, renderActivity, lowPowerMode, reducedResourceUsage) {
        case (_, .critical, _, _, _): .minimal
        case (.disabled, _, _, _, _): .still
        case (.reduced, _, _, _, _), (_, .serious, _, _, _): .reduced
        case (_, _, .paused, _, _): .paused
        case (_, .fair, _, _, _), (_, _, .throttled, _, _), (_, _, _, true, _), (_, _, _, _, true): .balanced
        case (.system, .nominal, .active, false, false): .full
        @unknown default: .balanced
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class EffectPowerState {
    static let shared = EffectPowerState()

    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    private var state = (thermal: ProcessInfo.processInfo.thermalState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)

    private init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(for: ProcessInfo.PowerStateDidChangeMessage.self) { [weak self] _ in await self?.refresh() },
            center.addObserver(for: ProcessInfo.ThermalStateDidChangeMessage.self) { [weak self] _ in await self?.refresh() }
        ]
    }

    func budget(for activity: RenderActivity, motion: MotionPolicy, reducedResourceUsage: Bool = false) -> EffectBudget {
        EffectBudget.resolve(
            renderActivity: activity, motionPolicy: motion, thermalState: state.thermal, lowPowerMode: state.lowPower, reducedResourceUsage: reducedResourceUsage)
    }

    private func refresh() { state = (ProcessInfo.processInfo.thermalState, ProcessInfo.processInfo.isLowPowerModeEnabled) }
}
