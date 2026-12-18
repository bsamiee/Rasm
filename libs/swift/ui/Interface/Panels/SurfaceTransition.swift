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
        let final: SurfaceTransitionSample
        let onComplete: (@MainActor () -> Void)?
        var dynamicsState: SecondOrderDynamics.State<AnimatablePair<Double, Double>>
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

    func updateActivity(_ activity: RenderActivity) {
        switch (active, activity) {
        case (let transition?, .paused):
            let window = transition.window
            let final = transition.final
            let completion = transition.onComplete
            cancel()
            window?.alphaValue = min(max(final.opacity, 0), 1)
            completion?()
        case (let transition?, _): transition.pacer.updateActivity(activity)
        case (nil, _): break
        }
    }

    func stage(_ window: NSWindow, for configuration: SurfaceTransitionConfiguration) {
        switch active?.window {
        case let current? where current === window: break
        default: window.alphaValue = configuration.openDuration > 0 ? 0 : 1
        }
    }

    func animate(
        window: NSWindow?, phase: SurfaceTransitionPhase, configuration: SurfaceTransitionConfiguration, activity: RenderActivity = .active, anchorAtTop: Bool = false,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        let interruption = window.flatMap { window in active.flatMap { current in current.window === window ? current.dynamicsState : nil } }
        cancel()

        let duration = configuration.duration(for: phase)
        let final = configuration.sample(phase: phase, progress: 1)

        switch (window, duration > 0 && !activity.isPaused ? window.flatMap { $0.screen ?? NSScreen.main } : nil) {
        case (let window?, let screen?):
            let initialSample =
                interruption.map { previous in SurfaceTransitionSample(opacity: min(max(previous.position.first, 0), 1), scale: CGFloat(max(0.01, previous.position.second))) }
                ?? configuration.sample(phase: phase, progress: 0)
            let start = CACurrentMediaTime()
            let target = AnimatablePair(final.opacity, Double(final.scale))
            let initialPosition = AnimatablePair(initialSample.opacity, Double(initialSample.scale))
            let initialVelocity = interruption?.velocity ?? .zero
            let parameters = SecondOrderDynamicsParameters(frequency: max(1.0, 0.9 / duration), damping: 1.0, response: 0) ?? .snappy
            let dynamics = SecondOrderDynamics(parameters: parameters)
            let initialState = SecondOrderDynamics.State(position: initialPosition, velocity: initialVelocity, at: start, target: target)
            let id = UUID()
            let content = window.contentView
            content?.wantsLayer = true
            let layer = content?.layer
            let transform = layer?.transform ?? CATransform3DIdentity
            let pacer = FramePacer { [weak self, weak window] tick in
                switch (self, window) {
                case (let animator?, let window?) where animator.active?.id == id:
                    let current = animator.active?.dynamicsState ?? initialState
                    let next = dynamics.sample(target: target, at: tick.targetTimestamp, from: current)
                    let clampedOpacity = min(max(next.position.first, 0), 1)
                    let clampedScale = CGFloat(max(0.01, next.position.second))
                    animator.active?.dynamicsState = next
                    animator.apply(SurfaceTransitionSample(opacity: clampedOpacity, scale: clampedScale), to: window)
                    let finished = next.isAtRest || (tick.targetTimestamp - start) >= max(duration * 2.5, 0.05)
                    switch finished ? Optional(onComplete) : nil {
                    case let completion?:
                        animator.cancel()
                        window.alphaValue = min(max(final.opacity, 0), 1)
                        completion?()
                    case nil: break
                    }
                case (let animator?, nil) where animator.active?.id == id: animator.cancel()
                default: break
                }
            }
            pacer.updateActivity(activity)
            active = Transition(
                id: id, window: window, layer: layer, transform: transform, pacer: pacer, anchorAtTop: anchorAtTop, final: final, onComplete: onComplete, dynamicsState: initialState,
                scale: initialSample.scale)
            apply(initialSample, to: window)
            pacer.attach(to: screen)

        default:
            window?.alphaValue = final.opacity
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

extension SurfaceTransitionConfiguration {
    func sample(phase: SurfaceTransitionPhase, progress: Double) -> SurfaceTransitionSample {
        let fraction = curve.value(at: min(max(progress, 0), 1))
        let opacity = phase == .opening ? fraction : 1 - fraction
        return SurfaceTransitionSample(opacity: opacity, scale: closedScale.addingProduct(1 - closedScale, CGFloat(opacity)))
    }
}
