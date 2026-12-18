public import CoreGraphics
public import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MotionEffectKind: Equatable, Sendable {
    case change(duration: Duration, cooldown: Duration = .zero, delay: Duration = .zero, repetitions: Int = 1, gap: Duration = .zero)
    case conditional
    case repeating(duration: Duration, every: Duration, delay: Duration = .zero)

    public static let defaultBurstDuration: Duration = .milliseconds(280)
}

public protocol MotionEffect: Equatable, Sendable {
    associatedtype EffectModifier: ViewModifier
    var kind: MotionEffectKind { get }
    var requiresSpatialMotion: Bool { get }
    func makeModifier(phase: MotionEffectPhase) -> EffectModifier
}

extension MotionEffect { public var requiresSpatialMotion: Bool { false } }

// --- [MODELS] --------------------------------------------------------------------------

public struct MotionEffectPhase: Equatable, Sendable {
    public static let idle = Self(progress: 0, isActive: false, policy: .system, activity: .active)

    public let progress: Double
    public let isActive: Bool
    public let policy: MotionPolicy
    public let activity: RenderActivity

    public init(progress: Double, isActive: Bool, policy: MotionPolicy, activity: RenderActivity) {
        self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.isActive = isActive
        self.policy = policy
        self.activity = activity
    }
}

public struct PulseMotionEffect: MotionEffect {
    public let scale: CGFloat
    public let kind: MotionEffectKind
    public var requiresSpatialMotion: Bool { true }

    public init(scale: CGFloat = 1.06, duration: Duration = MotionEffectKind.defaultBurstDuration, cooldown: Duration = .zero, delay: Duration = .zero, repetitions: Int = 1, gap: Duration = .zero) {
        self.scale = scale.isFinite && scale > 0 ? scale : 1.06
        kind = .change(duration: duration, cooldown: cooldown, delay: delay, repetitions: repetitions, gap: gap)
    }

    public func makeModifier(phase: MotionEffectPhase) -> some ViewModifier { PulseEffectModifier(scale: scale, phase: phase) }
}

public struct ShakeMotionEffect: MotionEffect {
    public let amplitude: CGFloat
    public let cycles: Double
    public let kind: MotionEffectKind
    public var requiresSpatialMotion: Bool { true }

    public init(amplitude: CGFloat = 6, cycles: Double = 3, duration: Duration = .milliseconds(320), cooldown: Duration = .zero, delay: Duration = .zero, repetitions: Int = 1, gap: Duration = .zero) {
        self.amplitude = amplitude.isFinite ? amplitude : 6
        self.cycles = cycles.isFinite && cycles > 0 ? cycles : 3
        kind = .change(duration: duration, cooldown: cooldown, delay: delay, repetitions: repetitions, gap: gap)
    }

    public func makeModifier(phase: MotionEffectPhase) -> some ViewModifier { ShakeEffectModifier(amplitude: amplitude, cycles: cycles, phase: phase) }
}

private struct PulseEffectModifier: ViewModifier, Sendable {
    let scale: CGFloat
    let phase: MotionEffectPhase

    func body(content: Content) -> some View {
        let envelope = phase.isActive && phase.policy.permitsSpatialMotion ? sin(phase.progress * .pi) : 0
        let factor = 1 + (scale - 1) * envelope
        content.scaleEffect(factor)
    }
}

private struct ShakeEffectModifier: ViewModifier, Sendable {
    let amplitude: CGFloat
    let cycles: Double
    let phase: MotionEffectPhase

    func body(content: Content) -> some View {
        let active = phase.isActive && phase.policy.permitsSpatialMotion
        let damping = active ? 1 - phase.progress : 0
        let offset = active ? sin(phase.progress * cycles * 2 * .pi) * amplitude * damping : 0
        content.offset(x: offset)
    }
}

package struct MotionEffectSchedule: Equatable, Sendable {
    private var lastTriggeredAt: ContinuousClock.Instant?

    package init() {}

    package mutating func acceptTrigger(at now: ContinuousClock.Instant, cooldown: Duration) -> Bool {
        switch lastTriggeredAt {
        case let last? where last.duration(to: now) < max(.zero, cooldown): return false
        case nil, .some:
            lastTriggeredAt = now
            return true
        }
    }
}

private struct MotionEffectPlayback: Equatable {
    let start: ContinuousClock.Instant
    let duration: Duration
    let interval: Duration
    let repetitions: Int?
    var cursor: ContinuousClock.Instant

    func frame(at now: ContinuousClock.Instant, policy: MotionPolicy, activity: RenderActivity) -> MotionEffectPhase {
        let segment = segment(at: now)
        let progress = segment.start.map { start in start.duration(to: now) / duration }
        return MotionEffectPhase(progress: progress ?? 0, isActive: progress != nil, policy: policy, activity: activity)
    }

    func segment(at now: ContinuousClock.Instant) -> (start: ContinuousClock.Instant?, boundary: ContinuousClock.Instant?) {
        let elapsed = start.duration(to: now)
        return switch elapsed {
        case ..<Duration.zero: (nil, start)
        default:
            {
                let cycle = Int(exactly: (elapsed / interval).rounded(.down))
                return cycle.flatMap { index -> (ContinuousClock.Instant?, ContinuousClock.Instant?)? in
                    let cycleStart = start.advanced(by: interval * index)
                    let cycleEnd = cycleStart.advanced(by: duration)
                    let hasNext = repetitions.map { index < $0 - 1 } ?? true
                    return switch (repetitions, now) {
                    case (let count?, _) where index >= count: nil
                    case (_, ..<cycleEnd): (cycleStart, interval == duration && repetitions == nil ? nil : cycleEnd)
                    default: (nil, hasNext ? cycleStart.advanced(by: interval) : nil)
                    }
                } ?? (nil, nil)
            }()
        }
    }
}

public struct PolicyTransition<Base: Transition>: Transition {
    public let base: Base
    public let policy: MotionPolicy
    public let fallback: MotionFallback

    public init(_ base: Base, policy: MotionPolicy, fallback: MotionFallback = .fade) {
        self.base = base
        self.policy = policy
        self.fallback = fallback
    }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        switch policy.effectivePolicy(for: fallback) {
        case .system: base.apply(content: content, phase: phase)
        case .reduced: OpacityTransition().apply(content: content, phase: phase)
        case .disabled: content
        }
    }
}

extension PolicyTransition: Sendable where Base: Sendable {}

public struct ScaleFadeTransition: Transition, Sendable {
    public let scale: CGFloat
    public let anchor: UnitPoint
    public let blur: CGFloat

    public init(scale: CGFloat = MotionScale.defaultScaleFadeFactor, anchor: UnitPoint = .center, blur: CGFloat = 0) {
        self.scale = scale.isFinite && scale > 0 ? scale : MotionScale.defaultScaleFadeFactor
        self.anchor = anchor
        self.blur = blur.isFinite && blur >= 0 ? blur : 0
    }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        content.scaleEffect(phase.isIdentity ? 1 : scale, anchor: anchor).blur(radius: phase.isIdentity ? 0 : blur).opacity(phase.isIdentity ? 1 : 0)
    }
}

public struct SlideFadeTransition: Transition, Sendable {
    @Environment(\.layoutDirection) private var layoutDirection

    public let edge: Edge
    public let offset: CGFloat

    public init(edge: Edge, offset: CGFloat = MotionScale.defaultSlideFadeOffset) {
        self.edge = edge
        self.offset = offset.isFinite && offset >= 0 ? offset : MotionScale.defaultSlideFadeOffset
    }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        let sign: CGFloat = phase == .willAppear ? -1 : 1
        let horizontal = layoutDirection == .rightToLeft ? -offset : offset
        let shift: CGSize =
            switch (phase.isIdentity, edge) {
            case (true, _): .zero
            case (false, .leading): CGSize(width: -horizontal * sign, height: 0)
            case (false, .trailing): CGSize(width: horizontal * sign, height: 0)
            case (false, .top): CGSize(width: 0, height: -offset * sign)
            case (false, .bottom): CGSize(width: 0, height: offset * sign)
            }
        content.offset(shift).opacity(phase.isIdentity ? 1 : 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MotionEffect where Self == PulseMotionEffect {
    public static func pulse(
        scale: CGFloat = 1.06, duration: Duration = MotionEffectKind.defaultBurstDuration, cooldown: Duration = .zero, delay: Duration = .zero, repetitions: Int = 1, gap: Duration = .zero
    ) -> PulseMotionEffect { PulseMotionEffect(scale: scale, duration: duration, cooldown: cooldown, delay: delay, repetitions: repetitions, gap: gap) }
}

extension MotionEffect where Self == ShakeMotionEffect {
    public static func shake(
        amplitude: CGFloat = 6, cycles: Double = 3, duration: Duration = .milliseconds(320), cooldown: Duration = .zero, delay: Duration = .zero, repetitions: Int = 1, gap: Duration = .zero
    ) -> ShakeMotionEffect { ShakeMotionEffect(amplitude: amplitude, cycles: cycles, duration: duration, cooldown: cooldown, delay: delay, repetitions: repetitions, gap: gap) }
}

extension Transition where Self == ScaleFadeTransition {
    public static func scaleFade(scale: CGFloat = MotionScale.defaultScaleFadeFactor, anchor: UnitPoint = .center, blur: CGFloat = 0) -> ScaleFadeTransition {
        ScaleFadeTransition(scale: scale, anchor: anchor, blur: blur)
    }
}

extension Transition where Self == SlideFadeTransition {
    public static func slideFade(edge: Edge, offset: CGFloat = MotionScale.defaultSlideFadeOffset) -> SlideFadeTransition { SlideFadeTransition(edge: edge, offset: offset) }
}

extension Transition { public func respectingPolicy(_ policy: MotionPolicy, fallback: MotionFallback = .fade) -> PolicyTransition<Self> { PolicyTransition(self, policy: policy, fallback: fallback) } }

extension CALayer {
    @MainActor public func scrub(progress: Double, duration: CFTimeInterval) {
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        speed = 0
        timeOffset = duration.isFinite && duration > 0 ? clamped * duration : 0
    }
}

extension CAAnimation {
    public static func subrangeGroup(_ animations: [CAAnimation], startOffset: CFTimeInterval, duration: CFTimeInterval) -> CAAnimationGroup {
        let group = CAAnimationGroup()
        group.animations = animations
        group.beginTime = startOffset.isFinite ? startOffset : 0
        group.duration = duration.isFinite ? max(0, duration) : 0
        return group
    }

    public static func keyframeSegments(keyPath: String, values: [some Sendable], keyTimes: [Double], duration: CFTimeInterval) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.keyTimes = keyTimes.map(NSNumber.init(value:))
        animation.duration = duration.isFinite ? max(0, duration) : 0
        return animation
    }
}

extension View {
    public func motionEffect<Effect: MotionEffect, Trigger: Equatable>(_ effect: Effect, trigger: Trigger) -> some View { modifier(MotionEffectHost(effect: effect, activation: .change(trigger))) }

    public func motionEffect<Effect: MotionEffect>(_ effect: Effect, isActive: Bool, period: Duration = .seconds(1)) -> some View {
        modifier(MotionEffectHost<Effect, Bool>(effect: effect, activation: .condition(isActive, period: period)))
    }

    public func policyGlassTransition(_ transition: GlassEffectTransition = .materialize, fallback: MotionFallback = .fade) -> some View {
        modifier(PolicyGlassTransitionModifier(transition: transition, fallback: fallback))
    }

    public func motionContentTransition(_ transition: ContentTransition, value: some Equatable, animation: MotionScale.Token = .micro, fallback: MotionFallback = .fade) -> some View {
        modifier(MotionContentTransitionModifier(transition: transition, value: value, animation: animation, fallback: fallback))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionEffectHost<Effect: MotionEffect, Trigger: Equatable>: ViewModifier {
    enum Activation: Equatable {
        case change(Trigger)
        case condition(Bool, period: Duration)
    }

    private struct Input: Equatable {
        let activation: Activation
        let kind: MotionEffectKind
        let policy: MotionPolicy

        var canAnimate: Bool {
            switch activation {
            case .change: policy != .disabled
            case .condition(let enabled, _): enabled && policy.permitsAmbientMotion
            }
        }

        var isStatic: Bool {
            switch activation {
            case .change: false
            case .condition(let enabled, _): enabled && policy == .reduced
            }
        }
    }

    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @Environment(\.windowObserver) private var windowObserver
    @State private var cooldown = MotionEffectSchedule()
    @State private var playback: MotionEffectPlayback?

    let effect: Effect
    let activation: Activation

    func body(content: Content) -> some View {
        let windowPaused = windowObserver.map { observer in !observer.isVisible || observer.isOccluded || observer.isMiniaturized } ?? false
        let effectiveActivity = windowPaused ? RenderActivity.paused : activity
        let effective = effectiveActivity.isPaused ? .disabled : policy.effectivePolicy(for: effect.requiresSpatialMotion ? .cut : .fade)
        let input = Input(activation: activation, kind: effect.kind, policy: effective)
        let current = input.canAnimate ? playback : nil
        let segment = current.map { playback in playback.segment(at: playback.cursor) }
        let boundary = segment?.boundary
        TimelineView(.animation(minimumInterval: effectiveActivity.frameInterval, paused: segment?.start == nil || effectiveActivity.isPaused)) { _ in
            let phase =
                current?.frame(at: .now, policy: policy, activity: effectiveActivity)
                ?? MotionEffectPhase(progress: 0, isActive: input.isStatic, policy: policy, activity: effectiveActivity)
            content.modifier(effect.makeModifier(phase: phase))
        }.onChange(of: input, initial: true, update).onDisappear {
            playback = nil
            cooldown = MotionEffectSchedule()
        }.task(id: current) {
            switch boundary {
            case let boundary?:
                let delay = await Result(catching: { () async throws(any Error) in try await Task.sleep(until: boundary) })
                switch delay {
                case .success where !Task.isCancelled && playback == current: playback?.cursor = .now
                case .success, .failure: break
                }
            case nil: break
            }
        }
    }

    private func update(_ previous: Input, _ input: Input) {
        let timing: (duration: Duration, interval: Duration, delay: Duration, repetitions: Int?, cooldown: Duration) =
            switch (input.activation, input.kind) {
            case (.change, .change(let duration, let cooldown, let delay, let repetitions, let gap)): (duration, duration + max(.zero, gap), delay, repetitions, cooldown)
            case (.change, .conditional): (MotionEffectKind.defaultBurstDuration, MotionEffectKind.defaultBurstDuration, .zero, 1, .zero)
            case (.change, .repeating(let duration, _, let delay)): (duration, duration, delay, 1, .zero)
            case (.condition(_, let period), .change(let duration, _, let delay, _, let gap)): (duration, max(period, duration + max(.zero, gap)), delay, nil, .zero)
            case (.condition, .repeating(let duration, let interval, let delay)): (duration, max(duration, interval), delay, nil, .zero)
            case (.condition(_, let period), .conditional): (period, period, .zero, nil, .zero)
            }
        let now = ContinuousClock.now
        let activeActivation = input.canAnimate && timing.duration > .zero && (timing.repetitions ?? 1) > 0 ? Optional(input.activation) : nil
        switch activeActivation {
        case nil: playback = nil
        case .change? where input.activation == previous.activation: break
        case .some where cooldown.acceptTrigger(at: now, cooldown: timing.cooldown):
            playback = MotionEffectPlayback(start: now.advanced(by: max(.zero, timing.delay)), duration: timing.duration, interval: timing.interval, repetitions: timing.repetitions, cursor: now)
        case .some: break
        }
    }
}

private struct MotionContentTransitionModifier<Value: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let transition: ContentTransition
    let value: Value
    let animation: MotionScale.Token
    let fallback: MotionFallback

    func body(content: Content) -> some View {
        let resolved: ContentTransition =
            switch policy.effectivePolicy(for: fallback) {
            case .system: transition
            case .reduced: .opacity
            case .disabled: .identity
            }
        content.contentTransition(resolved).motionAnimation(animation, value: value, fallback: fallback)
    }
}

private struct PolicyGlassTransitionModifier: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let transition: GlassEffectTransition
    let fallback: MotionFallback

    func body(content: Content) -> some View {
        let effective: GlassEffectTransition =
            switch policy.effectivePolicy(for: fallback) {
            case .system: transition
            case .reduced: .materialize
            case .disabled: .identity
            }
        content.glassEffectTransition(effective)
    }
}
