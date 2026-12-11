public import Foundation
public import Motion

// --- [TYPES] ---------------------------------------------------------------------------

public enum EffectBudget: Hashable, CaseIterable, Sendable {
    case full
    case balanced
    case paused
    case reduced
    case minimal

    private var traits:
        (
            hz: Int?,
            interval: TimeInterval?,
            isPaused: Bool,
            permitsShaders: Bool,
            maxBlurTaps: Int,
            sampleScale: Double,
            transitionDuration: TimeInterval,
        )
    {
        switch self {
            case .full: (120, 1.0 / 120.0, false, true, 12, 1.0, 0.28)
            case .balanced: (60, 1.0 / 60.0, false, true, 6, 0.75, 0.22)
            case .paused: (0, nil, true, true, 6, 0.75, MotionScale.reducedDuration)
            case .reduced: (0, nil, true, true, 4, 0.5, MotionScale.reducedDuration)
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
        renderActivity: RenderActivity = .active,
        motionPolicy: MotionPolicy = .system,
        thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
        lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
    ) -> Self {
        switch (motionPolicy, thermalState, renderActivity, lowPowerMode) {
            case (.disabled, _, _, _), (_, .critical, _, _):
                .minimal
            case (.reduced, _, _, _), (_, .serious, _, _):
                .reduced
            case (_, _, .paused, _):
                .paused
            case (_, .fair, _, _), (_, _, .throttled, _), (_, _, _, true):
                .balanced
            case (.system, .nominal, .active, false):
                .full
            @unknown default:
                .balanced
        }
    }
}
