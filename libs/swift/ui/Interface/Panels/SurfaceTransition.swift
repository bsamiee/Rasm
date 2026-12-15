internal import AppKit
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

package enum SurfaceTransitionPhase: Equatable, Sendable {
    case opening
    case closing
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SurfaceTransitionConfiguration: Equatable, Sendable {
    public static var defaultClosedScale: CGFloat { MotionScale.defaultScaleFadeFactor }
    private static var defaultOpenDuration: TimeInterval { MotionScale.defaultPanelOpenDuration }
    private static var defaultCloseDuration: TimeInterval { MotionScale.defaultPanelCloseDuration }

    public let openDuration: TimeInterval
    public let closeDuration: TimeInterval
    public let closedScale: CGFloat
    public let curve: UnitCurve

    public static let standard = Self(openDuration: defaultOpenDuration, closeDuration: defaultCloseDuration, closedScale: defaultClosedScale, curve: .easeOut)

    public static let reduced = resolved(for: .reduced)

    public static let instant = Self(openDuration: 0, closeDuration: 0, closedScale: 1, curve: .linear)

    public init(openDuration: TimeInterval, closeDuration: TimeInterval, closedScale: CGFloat = MotionScale.defaultScaleFadeFactor, curve: UnitCurve = .easeOut) {
        self.openDuration = openDuration.isFinite ? max(0, openDuration) : 0
        self.closeDuration = closeDuration.isFinite ? max(0, closeDuration) : 0
        self.closedScale = closedScale.isFinite && closedScale > 0 ? closedScale : Self.defaultClosedScale
        self.curve = curve
    }

    package static func resolved(for policy: MotionPolicy, scale: MotionScale = .standard, configuration: Self? = nil) -> Self {
        switch policy {
        case .system: configuration ?? Self(openDuration: scale.panelOpenDuration, closeDuration: scale.panelCloseDuration, closedScale: scale.scaleFadeFactor, curve: scale.decelerateCurve)
        case .reduced:
            Self(
                openDuration: min(configuration?.openDuration ?? scale.reducedDuration, scale.reducedDuration),
                closeDuration: min(configuration?.closeDuration ?? scale.reducedDuration, scale.reducedDuration), closedScale: 1, curve: scale.decelerateCurve)
        case .disabled: .instant
        }
    }

    package func duration(for phase: SurfaceTransitionPhase) -> TimeInterval {
        switch phase {
        case .opening: openDuration
        case .closing: closeDuration
        }
    }
}

package struct SurfaceTransitionSample: Equatable, Sendable {
    public let opacity: Double
    public let scale: CGFloat
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class SurfaceTransitionAnimator {
    private struct Transition {
        let id: UUID
        weak var window: NSWindow?
        weak var layer: CALayer?
        let transform: CATransform3D
        let pacer: FramePacer
        let anchorAtTop: Bool
        var scale: CGFloat
    }

    private var active: Transition?

    isolated deinit { cancel() }

    func cancel() {
        switch active.take() {
        case let transition?:
            transition.pacer.stop()
            Self.applyTransform(transition.transform, to: transition.layer)
        case nil: break
        }
    }

    func stage(_ window: NSWindow, for configuration: SurfaceTransitionConfiguration) {
        switch active?.window {
        case let current? where current === window: break
        default: window.alphaValue = configuration.openDuration > 0 ? 0 : 1
        }
    }

    func animate(window: NSWindow, phase: SurfaceTransitionPhase, configuration: SurfaceTransitionConfiguration, anchorAtTop: Bool = false, onComplete: (@MainActor () -> Void)? = nil) {
        let interruption = active.flatMap { transition in transition.window === window ? SurfaceTransitionSample(opacity: window.alphaValue, scale: transition.scale) : nil }
        cancel()

        let duration = configuration.duration(for: phase)
        let final = SurfaceTransitionMath.interpolate(phase: phase, progress: 1, configuration: configuration)

        switch window.screen ?? NSScreen.main {
        case let screen? where duration > 0:
            let initial = interruption ?? SurfaceTransitionMath.interpolate(phase: phase, progress: 0, configuration: configuration)
            let id = UUID()
            let start = CACurrentMediaTime()
            let content = window.contentView
            content?.wantsLayer = true
            let layer = content?.layer
            let transform = layer?.transform ?? CATransform3DIdentity
            let pacer = FramePacer { [weak self, weak window] tick in
                switch (self, window) {
                case (let animator?, let window?) where animator.active?.id == id:
                    let progress = min(max((tick.targetTimestamp - start) / duration, 0), 1)
                    let elapsed = configuration.curve.value(at: progress)
                    animator.apply(initial.interpolated(toward: final, fraction: elapsed), to: window)
                    switch progress {
                    case 1...:
                        animator.cancel()
                        onComplete?()
                    default: break
                    }
                case (let animator?, nil) where animator.active?.id == id: animator.cancel()
                default: break
                }
            }
            active = Transition(id: id, window: window, layer: layer, transform: transform, pacer: pacer, anchorAtTop: anchorAtTop, scale: initial.scale)
            apply(initial, to: window)
            pacer.attach(to: screen)

        default:
            window.alphaValue = final.opacity
            onComplete?()
        }
    }

    private func apply(_ sample: SurfaceTransitionSample, to window: NSWindow) {
        window.alphaValue = min(max(sample.opacity, 0), 1)
        active?.scale = sample.scale
        switch (active, active?.layer) {
        case (let transition?, let layer?):
            let correction = transition.anchorAtTop ? 1 - sample.scale : 0
            let top: CGFloat = layer.isGeometryFlipped ? 0 : 1
            let x = (0.5 - layer.anchorPoint.x) * layer.bounds.width * correction
            let y = (top - layer.anchorPoint.y) * layer.bounds.height * correction
            let offset = CATransform3DTranslate(transition.transform, x, y, 0)
            Self.applyTransform(CATransform3DScale(offset, sample.scale, sample.scale, 1), to: layer)
        default: break
        }
    }

    private static func applyTransform(_ transform: CATransform3D, to layer: CALayer?) {
        switch layer {
        case let layer?:
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = transform
            CATransaction.commit()
        case nil: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceTransitionSample {
    fileprivate func interpolated(toward end: Self, fraction: Double) -> Self { Self(opacity: opacity + (end.opacity - opacity) * fraction, scale: scale + (end.scale - scale) * CGFloat(fraction)) }
}

package enum SurfaceTransitionMath: Sendable {
    package static func interpolate(phase: SurfaceTransitionPhase, progress: Double, configuration: SurfaceTransitionConfiguration) -> SurfaceTransitionSample {
        let (initial, final): (SurfaceTransitionSample, SurfaceTransitionSample) =
            switch phase {
            case .opening: (SurfaceTransitionSample(opacity: 0, scale: configuration.closedScale), SurfaceTransitionSample(opacity: 1, scale: 1))
            case .closing: (SurfaceTransitionSample(opacity: 1, scale: 1), SurfaceTransitionSample(opacity: 0, scale: configuration.closedScale))
            }
        return initial.interpolated(toward: final, fraction: configuration.curve.value(at: min(max(progress, 0), 1)))
    }
}
