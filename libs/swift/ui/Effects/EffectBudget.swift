public import Foundation
public import Interface
internal import Observation

// --- [TYPES] ---------------------------------------------------------------------------

public enum EffectBudget: Hashable, CaseIterable, Sendable {
    case full
    case balanced
    case paused
    case reduced
    case still
    case minimal

    private var traits: (hz: Int?, interval: TimeInterval?, isPaused: Bool, permitsShaders: Bool, maxBlurTaps: Int, sampleScale: Double, transitionDuration: TimeInterval) {
        switch self {
        case .full: (nil, nil, false, true, 12, 1.0, 0.28)
        case .balanced: (60, 1.0 / 60.0, false, true, 6, 0.75, 0.22)
        case .paused: (0, nil, true, true, 6, 0.75, MotionScale.reducedDuration)
        case .reduced: (0, nil, true, true, 4, 0.5, MotionScale.reducedDuration)
        case .still: (0, nil, true, true, 6, 0.75, 0.0)
        case .minimal: (0, nil, true, false, 0, 0.0, 0.0)
        }
    }

    public var effectiveHz: Int? { traits.hz }

    public var frameInterval: TimeInterval? { traits.interval }

    public var isPaused: Bool { traits.isPaused }

    public var permitsShaders: Bool { traits.permitsShaders }

    public var maxBlurTaps: Int { traits.maxBlurTaps }

    public var sampleScale: Double { traits.sampleScale }

    public var transitionDuration: TimeInterval { traits.transitionDuration }

    // --- [OPERATIONS]

    public static func resolve(
        renderActivity: RenderActivity = .active, motionPolicy: MotionPolicy = .system, thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    ) -> Self {
        switch (motionPolicy, thermalState, renderActivity, lowPowerMode) {
        case (_, .critical, _, _): .minimal
        case (.disabled, _, _, _): .still
        case (.reduced, _, _, _), (_, .serious, _, _): .reduced
        case (_, _, .paused, _): .paused
        case (_, .fair, _, _), (_, _, .throttled, _), (_, _, _, true): .balanced
        case (.system, .nominal, .active, false): .full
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

    func budget(for activity: RenderActivity, motion: MotionPolicy) -> EffectBudget {
        EffectBudget.resolve(renderActivity: activity, motionPolicy: motion, thermalState: state.thermal, lowPowerMode: state.lowPower)
    }

    private func refresh() { state = (ProcessInfo.processInfo.thermalState, ProcessInfo.processInfo.isLowPowerModeEnabled) }
}
