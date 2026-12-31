internal import AppKit
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum SurfaceTransitionPhase: Equatable, Sendable {
    case opening
    case closing
}

struct SurfaceTransitionSample: Equatable, Sendable {
    let opacity: Double
    let scale: CGFloat
}

public struct SurfaceTransitionConfiguration: Equatable, Sendable {
    public static var defaultClosedScale: CGFloat { Motion().scaleFadeFactor }

    public static let standard = resolved(for: .system)
    public static let reduced = resolved(for: .reduced)
    public static let instant = Self(openDuration: 0, closeDuration: 0, closedScale: 1, curve: .linear)

    public let openDuration: TimeInterval
    public let closeDuration: TimeInterval
    public let closedScale: CGFloat
    public let curve: UnitCurve

    public init(openDuration: TimeInterval, closeDuration: TimeInterval, closedScale: CGFloat = Self.defaultClosedScale, curve: UnitCurve = Motion().decelerateCurve) {
        self.openDuration = openDuration.isFinite ? max(0, openDuration) : 0
        self.closeDuration = closeDuration.isFinite ? max(0, closeDuration) : 0
        self.closedScale = closedScale.positiveFinite ?? Self.defaultClosedScale
        self.curve = curve
    }

    static func resolved(for policy: Motion.Policy, scale: Motion = Motion(), configuration: Self? = nil) -> Self {
        switch policy {
        case .system: configuration ?? Self(openDuration: scale.panelOpenDuration, closeDuration: scale.panelCloseDuration, closedScale: scale.scaleFadeFactor, curve: scale.decelerateCurve)
        case .reduced:
            Self(
                openDuration: min(configuration?.openDuration ?? scale.reducedDuration, scale.reducedDuration),
                closeDuration: min(configuration?.closeDuration ?? scale.reducedDuration, scale.reducedDuration), closedScale: 1, curve: configuration?.curve ?? scale.decelerateCurve)
        case .disabled: .instant
        }
    }

    func duration(for phase: SurfaceTransitionPhase) -> TimeInterval {
        switch phase {
        case .opening: openDuration
        case .closing: closeDuration
        }
    }
}

extension SurfaceTransitionConfiguration {
    func sample(phase: SurfaceTransitionPhase, progress: Double, from interruption: SurfaceTransitionSample? = nil) -> SurfaceTransitionSample {
        let visible = SurfaceTransitionSample(opacity: 1, scale: 1)
        let hidden = SurfaceTransitionSample(opacity: 0, scale: closedScale)
        let (start, end) = phase == .opening ? (hidden, visible) : (visible, hidden)
        let initial = interruption ?? start
        let fraction = curve.value(at: min(max(progress, 0), 1))
        let opacity = initial.opacity.addingProduct(end.opacity - initial.opacity, fraction)
        return SurfaceTransitionSample(opacity: min(max(opacity, 0), 1), scale: initial.scale.addingProduct(end.scale - initial.scale, CGFloat(fraction)))
    }
}

@MainActor final class SurfaceTransitionAnimator {
    @MainActor private struct Transition {
        let id: UUID
        weak var window: NSWindow?
        weak var layer: CALayer?
        let transform: CATransform3D
        let pacer: FramePacer
        let anchorAtTop: Bool
        let final: SurfaceTransitionSample
        let onComplete: (@MainActor () -> Void)?
        var sample: SurfaceTransitionSample

        func apply() {
            layer?.apply(transform, scale: sample.scale, anchorAtTop: anchorAtTop)
            window?.alphaValue = sample.opacity
        }

        func stop() {
            pacer.stop()
            layer?.apply(transform)
        }

        func finish() {
            stop()
            window?.alphaValue = final.opacity
            onComplete?()
        }
    }

    private var active: Transition?

    isolated deinit { cancel() }

    func stage(_ window: NSWindow?, for configuration: SurfaceTransitionConfiguration) {
        let staged = active?.window === window ? nil : window
        staged?.alphaValue = configuration.openDuration > 0 ? 0 : 1
    }

    func animate(
        window: NSWindow?, phase: SurfaceTransitionPhase, configuration: SurfaceTransitionConfiguration, activity: RenderActivity = .active, anchorAtTop: Bool = false,
        onComplete: (@MainActor () -> Void)? = nil
    ) {
        let interruption = active?.window === window ? active?.sample : nil
        cancel()

        let duration = configuration.duration(for: phase)
        let final = configuration.sample(phase: phase, progress: 1)

        switch (window, window.flatMap { $0.screen ?? NSScreen.main }) {
        case (let window?, let screen?) where duration > 0 && !activity.isPaused:
            let initial = interruption ?? configuration.sample(phase: phase, progress: 0)
            let start = CACurrentMediaTime()
            let id = UUID()
            let content = window.contentView
            content?.wantsLayer = true
            let layer = content?.layer
            let pacer = FramePacer(activity: activity) { [weak self] tick in
                let progress = (tick.targetTimestamp - start) / duration
                switch (self?.active?.id, self?.active?.window) {
                case (id?, nil): self?.cancel()
                case (id?, .some) where progress >= 1: self?.active.take()?.finish()
                case (id?, .some):
                    self?.active?.sample = configuration.sample(phase: phase, progress: progress, from: initial)
                    self?.active?.apply()
                default: ()
                }
            }
            active = Transition(
                id: id, window: window, layer: layer, transform: layer?.transform ?? CATransform3DIdentity, pacer: pacer, anchorAtTop: anchorAtTop, final: final, onComplete: onComplete,
                sample: initial)
            pacer.attach(to: screen)
            active?.apply()
        default:
            window?.alphaValue = final.opacity
            onComplete?()
        }
    }

    func updateActivity(_ activity: RenderActivity) {
        switch activity {
        case .paused: active.take()?.finish()
        case .active, .throttled: active?.pacer.activity = activity
        }
    }

    func cancel() { active.take()?.stop() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    @MainActor fileprivate func apply(_ base: CATransform3D, scale: CGFloat = 1, anchorAtTop: Bool = false) {
        let correction = anchorAtTop ? 1 - scale : 0
        let top: CGFloat = isGeometryFlipped ? 0 : 1
        let x = (0.5 - anchorPoint.x) * bounds.width * correction
        let y = (top - anchorPoint.y) * bounds.height * correction
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        transform = CATransform3DScale(CATransform3DTranslate(base, x, y, 0), scale, scale, 1)
        CATransaction.commit()
    }
}
