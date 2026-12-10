public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MotionScale: Equatable, Hashable, Sendable {
    // --- [TOKENS]

    public enum Token: CaseIterable, Hashable, Sendable {
        case instant
        case micro
        case snappy
        case smooth
        case gentle
        case bouncy
    }

    public static let reducedDuration: TimeInterval = 0.14
    public static let standard = Self()

    public var micro: Spring
    public var snappy: Spring
    public var smooth: Spring
    public var gentle: Spring
    public var bouncy: Spring
    public var standardCurve: UnitCurve
    public var accelerateCurve: UnitCurve
    public var decelerateCurve: UnitCurve
    public var sharpCurve: UnitCurve
    public var reducedDuration: TimeInterval

    public init(
        micro: Spring = Spring(duration: 0.16, bounce: 0.0),
        snappy: Spring = .snappy(duration: 0.26),
        smooth: Spring = .smooth(duration: 0.36),
        gentle: Spring = .smooth(duration: 0.52),
        bouncy: Spring = .bouncy(duration: 0.42),
        standardCurve: UnitCurve = .easeInOut,
        accelerateCurve: UnitCurve = .easeIn,
        decelerateCurve: UnitCurve = .easeOut,
        sharpCurve: UnitCurve = .bezier(startControlPoint: UnitPoint(x: 0.4, y: 0), endControlPoint: UnitPoint(x: 0.2, y: 1)),
        reducedDuration: TimeInterval = Self.reducedDuration,
    ) {
        self.micro = micro
        self.snappy = snappy
        self.smooth = smooth
        self.gentle = gentle
        self.bouncy = bouncy
        self.standardCurve = standardCurve
        self.accelerateCurve = accelerateCurve
        self.decelerateCurve = decelerateCurve
        self.sharpCurve = sharpCurve
        self.reducedDuration = reducedDuration.isFinite && reducedDuration > 0 ? reducedDuration : Self.reducedDuration
    }

    // --- [RESOLUTION]

    public static var reducedCrossfade: Animation {
        standard.reducedCrossfadeAnimation
    }

    public var reducedCrossfadeAnimation: Animation {
        .timingCurve(decelerateCurve, duration: reducedDuration)
    }

    public func spring(for token: Token) -> Spring? {
        switch token {
            case .instant: nil
            case .micro: micro
            case .snappy: snappy
            case .smooth: smooth
            case .gentle: gentle
            case .bouncy: bouncy
        }
    }

    public func animation(
        for token: Token,
        policy: MotionPolicy = .system,
        fallback: MotionFallback = .fade,
    ) -> Animation? {
        let base: Animation? = spring(for: token).map { spring in .spring(spring) }
        return policy.resolve(base, fallback: fallback, reducedAnimation: reducedCrossfadeAnimation)
    }

    public func animation(
        _ curve: UnitCurve,
        duration: TimeInterval,
        policy: MotionPolicy = .system,
        fallback: MotionFallback = .fade,
    ) -> Animation? {
        let base: Animation? = duration.isFinite && duration > 0 ? .timingCurve(curve, duration: duration) : nil
        return policy.resolve(base, fallback: fallback, reducedAnimation: reducedCrossfadeAnimation)
    }

    public static func relativeVelocity(gestureVelocity: Double, from current: Double, to target: Double) -> Double {
        let distance = target - current
        guard gestureVelocity.isFinite, distance.isFinite, abs(distance) > 1e-9 else { return 0 }
        return gestureVelocity / distance
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var motionScale: MotionScale = .standard
}
