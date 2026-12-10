public import AppKit
public import Motion
public import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceTransitionPhase: Equatable, Sendable {
    case opening
    case closing
}

public enum SurfaceTransitionCurve: Equatable, Sendable {
    case easeOut
    case easeInOut
    case linear

    public var unitCurve: UnitCurve {
        switch self {
            case .linear: .linear
            case .easeOut: .easeOut
            case .easeInOut: .easeInOut
        }
    }

    public var caTimingFunction: CAMediaTimingFunction {
        switch self {
            case .linear: CAMediaTimingFunction(name: .linear)
            case .easeOut: CAMediaTimingFunction(name: .easeOut)
            case .easeInOut: CAMediaTimingFunction(name: .easeInEaseOut)
        }
    }

    public func sample(_ t: Double) -> Double {
        unitCurve.value(at: min(max(t, 0), 1))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SurfaceTransitionConfiguration: Equatable, Sendable {
    public static let defaultClosedScale: CGFloat = 0.96
    private static let defaultOpenDuration: TimeInterval = 0.18
    private static let defaultCloseDuration: TimeInterval = 0.14

    public let openDuration: TimeInterval
    public let closeDuration: TimeInterval
    public let closedScale: CGFloat
    public let curve: SurfaceTransitionCurve

    public static let standard = Self(
        openDuration: defaultOpenDuration,
        closeDuration: defaultCloseDuration,
        closedScale: defaultClosedScale,
        curve: .easeOut,
    )

    public static let reduced = Self(
        openDuration: MotionScale.reducedDuration,
        closeDuration: MotionScale.reducedDuration,
        closedScale: 1,
        curve: .easeInOut,
    )

    public static let instant = Self(
        openDuration: 0,
        closeDuration: 0,
        closedScale: 1,
        curve: .linear,
    )

    public init(
        openDuration: TimeInterval,
        closeDuration: TimeInterval,
        closedScale: CGFloat = Self.defaultClosedScale,
        curve: SurfaceTransitionCurve = .easeOut,
    ) {
        self.openDuration = max(0, openDuration)
        self.closeDuration = max(0, closeDuration)
        self.closedScale = closedScale
        self.curve = curve
    }

    public static func resolved(for policy: MotionPolicy) -> Self {
        switch policy {
            case .system: .standard
            case .reduced: .reduced
            case .disabled: .instant
        }
    }

    public func duration(for phase: SurfaceTransitionPhase) -> TimeInterval {
        switch phase {
            case .opening: openDuration
            case .closing: closeDuration
        }
    }
}

public struct SurfaceTransitionSample: Equatable, Sendable {
    public let opacity: Double
    public let scale: CGFloat
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class SurfaceTransitionAnimator {
    private static let scaleAnimationKey = "windowing.surface.scale"

    private var activeToken = UUID()
    private var framePacer: FramePacer?
    private weak var targetWindow: NSWindow?

    public init() {}

    isolated deinit {
        cancel()
    }

    public func cancel() {
        activeToken = UUID()
        framePacer.take()?.stop()
        targetWindow?.contentView?.layer?.removeAnimation(forKey: Self.scaleAnimationKey)
        targetWindow = nil
    }

    public func animate(
        window: NSWindow,
        phase: SurfaceTransitionPhase,
        configuration: SurfaceTransitionConfiguration,
        onComplete: (@MainActor () -> Void)? = nil,
    ) {
        cancel()
        let duration = configuration.duration(for: phase)
        let targetAlpha: CGFloat = phase == .opening ? 1 : 0
        guard duration > 0, let screen = window.screen ?? NSScreen.main else {
            window.alphaValue = targetAlpha
            onComplete?()
            return
        }

        let token = activeToken
        targetWindow = window
        window.contentView?.wantsLayer = true
        if let contentLayer = window.contentView?.layer {
            applyScaleAnimation(layer: contentLayer, phase: phase, configuration: configuration, duration: duration)
        }

        window.alphaValue = CGFloat(SurfaceTransitionMath.interpolate(phase: phase, progress: 0, configuration: configuration).opacity)
        let startTimestamp = CACurrentMediaTime()
        let pacer = FramePacer { [weak self, weak window] tick in
            guard let self, activeToken == token else { return }
            guard let window else {
                cancel()
                return
            }
            let progress = min(max((tick.targetTimestamp - startTimestamp) / duration, 0), 1)
            let sample = SurfaceTransitionMath.interpolate(phase: phase, progress: progress, configuration: configuration)
            window.alphaValue = CGFloat(sample.opacity)
            guard progress >= 1, activeToken == token else { return }
            cancel()
            onComplete?()
        }
        framePacer = pacer
        pacer.attach(to: screen)
    }

    private func applyScaleAnimation(
        layer: CALayer,
        phase: SurfaceTransitionPhase,
        configuration: SurfaceTransitionConfiguration,
        duration: TimeInterval,
    ) {
        guard configuration.closedScale != 1 else { return }
        let (fromScale, toScale): (CGFloat, CGFloat) =
            switch phase {
                case .opening: (configuration.closedScale, 1)
                case .closing: (1, configuration.closedScale)
            }
        let animation = CABasicAnimation(keyPath: "transform.scale")
        animation.fromValue = fromScale
        animation.toValue = toScale
        animation.duration = duration
        animation.timingFunction = configuration.curve.caTimingFunction
        layer.add(animation, forKey: Self.scaleAnimationKey)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum SurfaceTransitionMath: Sendable {
    public static func interpolate(
        phase: SurfaceTransitionPhase,
        progress: Double,
        configuration: SurfaceTransitionConfiguration,
    ) -> SurfaceTransitionSample {
        let eased = configuration.curve.sample(progress)
        let alpha =
            switch phase {
                case .opening: eased
                case .closing: 1 - eased
            }
        let scale = configuration.closedScale + (1 - configuration.closedScale) * CGFloat(alpha)
        return SurfaceTransitionSample(opacity: alpha, scale: scale)
    }
}
