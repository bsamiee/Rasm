internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct ResponseSettings: Codable, Equatable, Sendable {
    public enum Path: String, CaseIterable, Codable, Sendable {
        case system
        case custom
    }

    public var path: Path?
    public var speed: Double?
    public var isAccelerated: Bool?
    public var curve: CurveCalibration.Request?
    public var parameters: ParametricCurve?
    public var direction: WheelEvent.Direction?
    public var usesFineSteps: Bool?
    public var duration: Duration?
    public var easing: Double?
    public var buttonMode: PointerFilter.ButtonMode?

    public var requiresPosting: Bool { path == .custom && (usesFineSteps == true || duration.map { duration in duration > .zero } == true) }

    public func merging(_ base: Self) -> Self {
        Self(
            path: path ?? base.path, speed: speed ?? base.speed, isAccelerated: isAccelerated ?? base.isAccelerated, curve: curve ?? base.curve, parameters: parameters ?? base.parameters,
            direction: direction ?? base.direction, usesFineSteps: usesFineSteps ?? base.usesFineSteps, duration: duration ?? base.duration, easing: easing ?? base.easing,
            buttonMode: buttonMode ?? base.buttonMode)
    }

    public var smoothing: WheelSmoothing? {
        get throws(PointerError) {
            try (path == .custom ? duration : nil).map { duration throws(PointerError) in try WheelSmoothing(duration: duration, easing: easing ?? WheelSmoothing.easings.lowerBound) }
        }
    }
}
