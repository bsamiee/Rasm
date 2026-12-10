public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MotionEffectKind: Equatable, Sendable {
    case change(duration: Duration, cooldown: Duration = .zero)
    case conditional

    public static let defaultBurstDuration: Duration = .milliseconds(280)

    var burstParameters: (duration: Duration, cooldown: Duration) {
        switch self {
            case .change(let duration, let cooldown): (max(.zero, duration), max(.zero, cooldown))
            case .conditional: (Self.defaultBurstDuration, .zero)
        }
    }
}

public protocol MotionEffectModifier: Equatable, Sendable {
    associatedtype EffectModifier: ViewModifier
    var kind: MotionEffectKind { get }
    var requiresSpatialMotion: Bool { get }
    func makeModifier(phase: MotionEffectPhase) -> EffectModifier
}

extension MotionEffectModifier {
    public var requiresSpatialMotion: Bool { false }
}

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

public struct PulseMotionEffect: MotionEffectModifier {
    public let scale: CGFloat
    public let kind: MotionEffectKind
    public var requiresSpatialMotion: Bool { true }

    public init(scale: CGFloat = 1.06, duration: Duration = MotionEffectKind.defaultBurstDuration, cooldown: Duration = .zero) {
        self.scale = scale.isFinite && scale > 0 ? scale : 1.06
        kind = .change(duration: duration, cooldown: cooldown)
    }

    public func makeModifier(phase: MotionEffectPhase) -> PulseEffectModifier {
        PulseEffectModifier(scale: scale, phase: phase)
    }
}

public struct ShakeMotionEffect: MotionEffectModifier {
    public let amplitude: CGFloat
    public let cycles: Double
    public let kind: MotionEffectKind
    public var requiresSpatialMotion: Bool { true }

    public init(amplitude: CGFloat = 6, cycles: Double = 3, duration: Duration = .milliseconds(320), cooldown: Duration = .zero) {
        self.amplitude = amplitude.isFinite ? amplitude : 6
        self.cycles = cycles.isFinite && cycles > 0 ? cycles : 3
        kind = .change(duration: duration, cooldown: cooldown)
    }

    public func makeModifier(phase: MotionEffectPhase) -> ShakeEffectModifier {
        ShakeEffectModifier(amplitude: amplitude, cycles: cycles, phase: phase)
    }
}

public struct PulseEffectModifier: ViewModifier, Sendable {
    public let scale: CGFloat
    public let phase: MotionEffectPhase

    public func body(content: Content) -> some View {
        let envelope = phase.isActive && phase.policy.permitsSpatialMotion ? sin(phase.progress * .pi) : 0
        let factor = 1 + (scale - 1) * envelope
        content.scaleEffect(factor)
    }
}

public struct ShakeEffectModifier: ViewModifier, Sendable {
    public let amplitude: CGFloat
    public let cycles: Double
    public let phase: MotionEffectPhase

    public func body(content: Content) -> some View {
        let active = phase.isActive && phase.policy.permitsSpatialMotion
        let damping = active ? 1 - phase.progress : 0
        let offset = active ? sin(phase.progress * cycles * 2 * .pi) * amplitude * damping : 0
        content.offset(x: offset)
    }
}

public struct MotionEffectSchedule: Equatable, Sendable {
    public private(set) var lastTriggeredAt: ContinuousClock.Instant?

    public init(lastTriggeredAt: ContinuousClock.Instant? = nil) {
        self.lastTriggeredAt = lastTriggeredAt
    }

    public mutating func admitTrigger(at now: ContinuousClock.Instant, cooldown: Duration) -> Bool {
        if let lastTriggeredAt, cooldown > .zero, lastTriggeredAt.duration(to: now) < cooldown {
            return false
        }
        lastTriggeredAt = now
        return true
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MotionEffectModifier where Self == PulseMotionEffect {
    public static func pulse(
        scale: CGFloat = 1.06,
        duration: Duration = MotionEffectKind.defaultBurstDuration,
        cooldown: Duration = .zero,
    ) -> PulseMotionEffect {
        PulseMotionEffect(scale: scale, duration: duration, cooldown: cooldown)
    }
}

extension MotionEffectModifier where Self == ShakeMotionEffect {
    public static func shake(
        amplitude: CGFloat = 6,
        cycles: Double = 3,
        duration: Duration = .milliseconds(320),
        cooldown: Duration = .zero,
    ) -> ShakeMotionEffect {
        ShakeMotionEffect(amplitude: amplitude, cycles: cycles, duration: duration, cooldown: cooldown)
    }
}

extension View {
    public func motionEffect<Effect: MotionEffectModifier, Trigger: Equatable>(
        _ effect: Effect,
        trigger: Trigger,
    ) -> some View {
        modifier(ChangeMotionEffectHost(effect: effect, trigger: trigger))
    }

    public func motionEffect<Effect: MotionEffectModifier>(
        _ effect: Effect,
        isActive: Bool,
    ) -> some View {
        modifier(ConditionalMotionEffectHost(effect: effect, isActive: isActive))
    }

    fileprivate func motionEffectTimeline<Effect: MotionEffectModifier>(
        effect: Effect,
        running: Bool,
        isActive: Bool,
        policy: MotionPolicy,
        activity: RenderActivity,
        progress: @escaping (ContinuousClock.Instant) -> Double,
    ) -> some View {
        TimelineView(.animation(minimumInterval: activity.frameInterval, paused: !running)) { _ in
            let phase = MotionEffectPhase(
                progress: running ? progress(.now) : 0,
                isActive: isActive,
                policy: policy,
                activity: activity,
            )
            modifier(effect.makeModifier(phase: phase))
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ChangeMotionEffectHost<Effect: MotionEffectModifier, Trigger: Equatable>: ViewModifier {
    private struct Burst: Equatable {
        let id: UInt64
        let startedAt: ContinuousClock.Instant
        let duration: Duration
    }

    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @State private var schedule = MotionEffectSchedule()
    @State private var burstGeneration: UInt64 = 0
    @State private var activeBurst: Burst?

    let effect: Effect
    let trigger: Trigger

    func body(content: Content) -> some View {
        let (duration, cooldown) = effect.kind.burstParameters
        let permitted = policy.permits(spatial: effect.requiresSpatialMotion) && !activity.isPaused
        let running = activeBurst != nil && permitted
        content
            .motionEffectTimeline(
                effect: effect,
                running: running,
                isActive: running,
                policy: policy,
                activity: activity,
            ) { now in
                activeBurst.flatMap { burst in
                    burst.duration > .zero ? burst.startedAt.duration(to: now) / burst.duration : 0
                } ?? 0
            }
            .onChange(of: trigger) { _, _ in
                guard permitted, duration > .zero else { return }
                let now = ContinuousClock.now
                guard schedule.admitTrigger(at: now, cooldown: cooldown) else { return }
                burstGeneration &+= 1
                activeBurst = Burst(id: burstGeneration, startedAt: now, duration: duration)
            }
            .onChange(of: permitted) { _, isPermitted in
                guard !isPermitted else { return }
                activeBurst = nil
            }
            .onDisappear { activeBurst = nil }
            .task(id: activeBurst?.id) {
                guard let burst = activeBurst else { return }
                guard (try? await ContinuousClock.continuous.sleep(for: burst.duration)) != nil else { return }
                guard activeBurst?.id == burst.id else { return }
                activeBurst = nil
            }
    }
}

private struct ConditionalMotionEffectHost<Effect: MotionEffectModifier>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @State private var startedAt: ContinuousClock.Instant?

    let effect: Effect
    let isActive: Bool

    func body(content: Content) -> some View {
        let permitted = isActive && policy.permits(spatial: effect.requiresSpatialMotion) && !activity.isPaused
        let running = permitted && policy.permitsAmbientMotion
        content
            .motionEffectTimeline(
                effect: effect,
                running: running,
                isActive: permitted,
                policy: policy,
                activity: activity,
            ) { now in
                startedAt.map { start in
                    max(0, start.duration(to: now) / .seconds(1)).truncatingRemainder(dividingBy: 1.0)
                } ?? 0
            }
            .onChange(of: running, initial: true) { _, active in
                startedAt = active ? .now : nil
            }
            .onDisappear { startedAt = nil }
    }
}
