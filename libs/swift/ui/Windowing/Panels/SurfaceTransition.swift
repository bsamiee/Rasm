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
    private static let opacityAnimationKey = "windowing.surface.opacity"
    private static let scaleAnimationKey = "windowing.surface.scale"
    private static let minimumStepDuration: TimeInterval = 0.001
    private static let preferredFrameRates = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)

    private var activeToken = UUID()
    private var displayLink: CADisplayLink?
    private var phase: SurfaceTransitionPhase = .opening
    private var configuration: SurfaceTransitionConfiguration = .standard
    private var startTimestamp: CFTimeInterval = 0
    private var completion: (@MainActor () -> Void)?
    private weak var targetWindow: NSWindow?

    public init() {}

    isolated deinit {
        displayLink?.invalidate()
        displayLink = nil
    }

    public func cancel() {
        activeToken = UUID()
        displayLink?.invalidate()
        displayLink = nil
        completion = nil
        if let layer = targetWindow?.contentView?.layer {
            layer.removeAnimation(forKey: Self.opacityAnimationKey)
            layer.removeAnimation(forKey: Self.scaleAnimationKey)
        }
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
        guard duration > 0 else {
            window.alphaValue = targetAlpha
            window.contentView?.layer?.opacity = Float(targetAlpha)
            onComplete?()
            return
        }

        let token = UUID()
        activeToken = token
        targetWindow = window
        self.phase = phase
        self.configuration = configuration
        self.startTimestamp = CACurrentMediaTime()
        self.completion = onComplete

        window.contentView?.wantsLayer = true
        if let contentLayer = window.contentView?.layer {
            applyLayerAnimations(layer: contentLayer, phase: phase, configuration: configuration, duration: duration)
        }

        let initial = SurfaceTransitionMath.interpolate(phase: phase, progress: 0, configuration: configuration)
        window.alphaValue = CGFloat(initial.opacity)

        if let screen = window.screen ?? NSScreen.main {
            let link = screen.displayLink(target: self, selector: #selector(stepDisplayLink(_:)))
            link.preferredFrameRateRange = Self.preferredFrameRates
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            finishTransition(token: token)
        }
    }

    private func applyLayerAnimations(
        layer: CALayer,
        phase: SurfaceTransitionPhase,
        configuration: SurfaceTransitionConfiguration,
        duration: TimeInterval,
    ) {
        let (fromOpacity, toOpacity): (Float, Float) =
            switch phase {
                case .opening: (0, 1)
                case .closing: (1, 0)
            }
        let opacityAnimation = CABasicAnimation(keyPath: "opacity")
        opacityAnimation.fromValue = fromOpacity
        opacityAnimation.toValue = toOpacity
        opacityAnimation.duration = duration
        opacityAnimation.timingFunction = configuration.curve.caTimingFunction
        layer.opacity = toOpacity
        layer.add(opacityAnimation, forKey: Self.opacityAnimationKey)

        guard configuration.closedScale != 1 else { return }
        let (fromScale, toScale): (CGFloat, CGFloat) =
            switch phase {
                case .opening: (configuration.closedScale, 1)
                case .closing: (1, configuration.closedScale)
            }
        let scaleAnimation = CABasicAnimation(keyPath: "transform.scale")
        scaleAnimation.fromValue = fromScale
        scaleAnimation.toValue = toScale
        scaleAnimation.duration = duration
        scaleAnimation.timingFunction = configuration.curve.caTimingFunction
        layer.add(scaleAnimation, forKey: Self.scaleAnimationKey)
    }

    @objc
    private func stepDisplayLink(_ link: CADisplayLink) {
        guard let window = targetWindow else {
            cancel()
            return
        }
        let token = activeToken
        let duration = max(configuration.duration(for: phase), Self.minimumStepDuration)
        let progress = min(max((link.timestamp - startTimestamp) / duration, 0), 1)
        let sample = SurfaceTransitionMath.interpolate(phase: phase, progress: progress, configuration: configuration)
        window.alphaValue = CGFloat(sample.opacity)
        guard progress >= 1 else { return }
        finishTransition(token: token)
    }

    private func finishTransition(token: UUID) {
        guard token == activeToken else { return }
        targetWindow?.alphaValue = phase == .opening ? 1 : 0
        displayLink?.invalidate()
        displayLink = nil
        let callback = completion
        completion = nil
        callback?()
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

public enum PixelAlignedWindowLayout: Sendable {
    public static func alignCoordinate(_ value: CGFloat, backingScaleFactor: CGFloat) -> CGFloat {
        let scale = backingScaleFactor > 0 ? backingScaleFactor : 1
        return (value * scale).rounded() / scale
    }

    public static func alignOrigin(_ point: CGPoint, backingScaleFactor: CGFloat) -> CGPoint {
        CGPoint(
            x: alignCoordinate(point.x, backingScaleFactor: backingScaleFactor),
            y: alignCoordinate(point.y, backingScaleFactor: backingScaleFactor),
        )
    }

    public static func alignRect(_ rect: CGRect, backingScaleFactor: CGFloat) -> CGRect {
        let minX = alignCoordinate(rect.minX, backingScaleFactor: backingScaleFactor)
        let minY = alignCoordinate(rect.minY, backingScaleFactor: backingScaleFactor)
        let maxX = alignCoordinate(rect.maxX, backingScaleFactor: backingScaleFactor)
        let maxY = alignCoordinate(rect.maxY, backingScaleFactor: backingScaleFactor)
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }
}
