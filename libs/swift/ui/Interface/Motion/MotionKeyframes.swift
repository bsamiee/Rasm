public import Foundation
public import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct MotionKeyframesModifier<Trigger: Equatable & SendableMetatype, Value: Sendable, Effect: VisualEffect, Track: Keyframes<Value> & SendableMetatype>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @State private var plays = 0

    let trigger: Trigger
    let initialValue: Value
    let effect: @Sendable (EmptyVisualEffect, Value) -> Effect
    let keyframes: (Value) -> Track

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: initialValue, trigger: plays) { [effect] view, value in
            view.visualEffect { base, _ in effect(base, value) }
        } keyframes: { value in
            keyframes(value)
        }.onChange(of: trigger) { plays += policy.permitsMotion && !activity.isPaused ? 1 : 0 }
    }
}

private struct RepeatingKeyframesModifier<Value: Sendable, Effect: VisualEffect, Track: Keyframes<Value> & SendableMetatype>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity

    let isActive: Bool
    let initialValue: Value
    let effect: @Sendable (EmptyVisualEffect, Value) -> Effect
    let keyframes: (Value) -> Track

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: initialValue, repeating: isActive && policy.permitsMotion && !activity.isPaused) { [effect] view, value in
            view.visualEffect { base, _ in effect(base, value) }
        } keyframes: { value in
            keyframes(value)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func motionKeyframes<Value: Sendable, Track: Keyframes<Value> & SendableMetatype>(
        initialValue: Value, trigger: some Equatable & SendableMetatype, effect: @escaping @Sendable (EmptyVisualEffect, Value) -> some VisualEffect,
        @KeyframesBuilder<Value> keyframes: @escaping (Value) -> Track
    ) -> some View { modifier(MotionKeyframesModifier(trigger: trigger, initialValue: initialValue, effect: effect, keyframes: keyframes)) }

    public func motionKeyframes<Value: Sendable, Track: Keyframes<Value> & SendableMetatype>(
        initialValue: Value, while isActive: Bool, effect: @escaping @Sendable (EmptyVisualEffect, Value) -> some VisualEffect, @KeyframesBuilder<Value> keyframes: @escaping (Value) -> Track
    ) -> some View { modifier(RepeatingKeyframesModifier(isActive: isActive, initialValue: initialValue, effect: effect, keyframes: keyframes)) }

    public func pulse(_ scale: CGFloat = 1.06, duration: TimeInterval = 0.28, delay: TimeInterval = 0, trigger: some Equatable & SendableMetatype) -> some View {
        motionKeyframes(initialValue: CGFloat(1), trigger: trigger) {
            $0.scaleEffect($1)
        } keyframes: { _ in
            pulseTrack(scale, duration: duration, delay: delay)
        }
    }

    public func pulse(_ scale: CGFloat = 1.06, duration: TimeInterval = 0.28, delay: TimeInterval = 0, while isActive: Bool) -> some View {
        motionKeyframes(initialValue: CGFloat(1), while: isActive) {
            $0.scaleEffect($1)
        } keyframes: { _ in
            pulseTrack(scale, duration: duration, delay: delay)
        }
    }

    public func shake(_ amplitude: CGFloat = 6, cycles: Int = 3, duration: TimeInterval = 0.32, delay: TimeInterval = 0, trigger: some Equatable & SendableMetatype) -> some View {
        let swings = cycles * 2
        let swingDuration = duration / Double(swings + 1)
        return motionKeyframes(initialValue: CGFloat.zero, trigger: trigger) { effect, offset in
            effect.offset(x: offset)
        } keyframes: { _ in
            KeyframeTrack {
                LinearKeyframe(0, duration: delay)
                KeyframeTrackContentBuilder<CGFloat>.buildArray(
                    (0..<swings).map { swing in CubicKeyframe((swing.isMultiple(of: 2) ? amplitude : -amplitude) * CGFloat(swings - swing) / CGFloat(swings), duration: swingDuration) })
                CubicKeyframe(0, duration: swingDuration)
            }
        }
    }
}

private func pulseTrack(_ scale: CGFloat, duration: TimeInterval, delay: TimeInterval) -> some Keyframes<CGFloat> & SendableMetatype {
    KeyframeTrack {
        LinearKeyframe(1, duration: delay)
        CubicKeyframe(scale, duration: duration / 2)
        CubicKeyframe(1, duration: duration / 2)
    }
}

extension CALayer {
    @MainActor public func scrub(progress: Double, duration: CFTimeInterval) {
        speed = 0
        timeOffset = min(max(0, progress), 1) * duration
    }
}
