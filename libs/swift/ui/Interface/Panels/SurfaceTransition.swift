internal import AppKit
internal import Desktop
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
    public var anchor: UnitPoint?

    public init(openDuration: TimeInterval, closeDuration: TimeInterval, closedScale: CGFloat = Self.defaultClosedScale, curve: UnitCurve = Motion().decelerateCurve, anchor: UnitPoint? = nil) {
        self.openDuration = openDuration.isFinite ? max(0, openDuration) : 0
        self.closeDuration = closeDuration.isFinite ? max(0, closeDuration) : 0
        self.closedScale = closedScale.positiveFinite ?? Self.defaultClosedScale
        self.curve = curve
        self.anchor = anchor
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

    func course(of phase: SurfaceTransitionPhase) -> (duration: TimeInterval, start: SurfaceTransitionSample, end: SurfaceTransitionSample) {
        let visible = SurfaceTransitionSample(opacity: 1, scale: 1)
        let hidden = SurfaceTransitionSample(opacity: 0, scale: closedScale)
        return switch phase {
        case .opening: (openDuration, hidden, visible)
        case .closing: (closeDuration, visible, hidden)
        }
    }

    func sample(phase: SurfaceTransitionPhase, progress: Double, from interruption: SurfaceTransitionSample? = nil) -> SurfaceTransitionSample {
        let (_, start, end) = course(of: phase)
        let initial = interruption ?? start
        let fraction = curve.value(at: min(max(progress, 0), 1))
        let opacity = initial.opacity.addingProduct(end.opacity - initial.opacity, fraction)
        return SurfaceTransitionSample(opacity: min(max(opacity, 0), 1), scale: initial.scale.addingProduct(end.scale - initial.scale, CGFloat(fraction)))
    }
}

@MainActor final class SurfaceTransitionAnimator {
    @MainActor private struct Transition {
        weak var window: NSWindow?
        weak var layer: CALayer?
        let transform: CATransform3D
        let pacer: FramePacer
        let configuration: SurfaceTransitionConfiguration
        let phase: SurfaceTransitionPhase
        let initial: SurfaceTransitionSample
        let onComplete: (@MainActor () -> Void)?
        private(set) var sample: SurfaceTransitionSample

        mutating func advance(to progress: Double) {
            sample = configuration.sample(phase: phase, progress: progress, from: initial)
            layer?.apply(transform, scale: sample.scale, anchor: configuration.anchor)
            window?.alphaValue = sample.opacity
        }

        func stop() {
            pacer.stop()
            layer?.apply(transform)
        }

        func finish() {
            stop()
            window?.alphaValue = configuration.course(of: phase).end.opacity
            onComplete?()
        }
    }

    private var active: Transition?

    isolated deinit { cancel() }

    func stage(_ window: NSWindow?, for configuration: SurfaceTransitionConfiguration) {
        let drawn = active?.window === window ? active?.sample.opacity : nil
        window?.alphaValue = drawn ?? (configuration.openDuration > 0 ? 0 : 1)
    }

    func animate(window: NSWindow?, phase: SurfaceTransitionPhase, configuration: SurfaceTransitionConfiguration, activity: RenderActivity = .active, onComplete: (@MainActor () -> Void)? = nil) {
        let interruption = active?.window === window ? active?.sample : nil
        cancel()

        let (duration, start, end) = configuration.course(of: phase)

        switch (window, window?.screen) {
        case (let window?, let screen?) where duration > 0 && !activity.isPaused:
            let initial = interruption ?? start
            let began = CACurrentMediaTime()
            let content = window.contentView
            content?.wantsLayer = true
            let layer = content?.layer
            let pacer = FramePacer(activity: activity) { [weak self] tick in
                let progress = (tick.targetTimestamp - began) / duration
                switch self?.active?.window {
                case nil: self?.cancel()
                case .some where progress >= 1: self?.active.take()?.finish()
                case .some: self?.active?.advance(to: progress)
                }
            }
            active = Transition(
                window: window, layer: layer, transform: layer?.transform ?? CATransform3DIdentity, pacer: pacer, configuration: configuration, phase: phase, initial: initial, onComplete: onComplete,
                sample: initial)
            pacer.attach(to: .screen(screen))
            active?.advance(to: 0)
        default:
            window?.alphaValue = end.opacity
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
    @MainActor fileprivate func apply(_ base: CATransform3D, scale: CGFloat = 1, anchor: UnitPoint? = nil) {
        let x = ((anchor?.x ?? anchorPoint.x) - anchorPoint.x) * bounds.width * (1 - scale)
        let y = ((anchor.map { isGeometryFlipped ? $0.y : 1 - $0.y } ?? anchorPoint.y) - anchorPoint.y) * bounds.height * (1 - scale)
        CATransaction.withoutActions { transform = CATransform3DScale(CATransform3DTranslate(base, x, y, 0), scale, scale, 1) }
    }
}
