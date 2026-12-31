internal import Desktop
public import Foundation
public import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct MotionKeyframesModifier<Trigger: Equatable & SendableMetatype, Value: Sendable, Effect: VisualEffect, Track: Keyframes<Value> & SendableMetatype>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @Environment(\.configuredTheme.motion.reducedDuration) private var duration
    @Environment(\.configuredTheme.controls.inactiveOpacity) private var opacity

    @State private var admitted = Motion.Policy.disabled
    @State private var plays = 0
    @State private var fades = 0

    let trigger: Trigger
    let initialValue: Value
    let fallback: Motion.Fallback
    let effect: @Sendable (EmptyVisualEffect, Value, GeometryProxy) -> Effect
    let keyframes: (Value) -> Track

    func body(content: Content) -> some View {
        let mode = activity.isPaused ? .disabled : policy.limited(by: fallback)
        let active = mode == admitted ? mode : .disabled
        content.keyframeAnimator(
            initialValue: initialValue, trigger: plays,
            content: { [effect, initialValue] view, value in view.visualEffect { base, proxy in effect(base, active.permitsMotion ? value : initialValue, proxy) } }, keyframes: keyframes
        ).keyframeAnimator(initialValue: CGFloat(1), trigger: fades) { view, value in
            view.opacity(active == .reduced ? Double(value) : 1)
        } keyframes: { value in
            pulseTrack(CGFloat(opacity), from: value, duration: duration, delay: 0)
        }.onChange(of: mode) { admitted = .disabled }.onChange(of: trigger) { (admitted, plays, fades) = (mode, plays + (mode == .system ? 1 : 0), fades + (mode == .reduced ? 1 : 0)) }
    }
}

private struct RepeatingKeyframesModifier<Value: Sendable, Effect: VisualEffect, Track: Keyframes<Value> & SendableMetatype>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity
    @Environment(\.configuredTheme.controls.inactiveOpacity) private var opacity

    let isActive: Bool
    let initialValue: Value
    let fallback: Motion.Fallback
    let effect: @Sendable (EmptyVisualEffect, Value, GeometryProxy) -> Effect
    let keyframes: (Value) -> Track

    func body(content: Content) -> some View {
        let mode = isActive && !activity.isPaused ? policy.limited(by: fallback) : .disabled
        content.keyframeAnimator(
            initialValue: initialValue, repeating: mode.permitsMotion,
            content: { [effect, initialValue] view, value in view.visualEffect { base, proxy in effect(base, mode.permitsMotion ? value : initialValue, proxy) } }, keyframes: keyframes
        ).keyframeAnimator(initialValue: CGFloat(1), repeating: mode == .reduced) { view, value in
            view.opacity(mode == .reduced ? Double(value) : 1)
        } keyframes: { value in
            let period = mode == .reduced ? KeyframeTimeline(initialValue: initialValue) { keyframes(initialValue) }.duration : 0
            pulseTrack(CGFloat(opacity), from: value, duration: period, delay: 0)
        }
    }
}

private struct SpinModifier<Trigger: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.renderActivity) private var activity

    @State private var turned = 0.0

    let trigger: Trigger
    let turns: Int
    let axis: (x: CGFloat, y: CGFloat, z: CGFloat)
    let perspective: CGFloat
    let spring: Spring

    func body(content: Content) -> some View {
        let active = policy.permitsMotion && !activity.isPaused && turns != 0
        content.rotation3DEffect(.degrees(active ? 360 * turned : 0), axis: axis, perspective: perspective).onChange(of: active) { turned = 0 }.onChange(of: trigger) {
            withAnimation(.motion(.custom(.spring(spring)))) { turned += active ? Double(turns) : 0 }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    @MainActor public func scrub(progress: Double, duration: CFTimeInterval) {
        speed = 0
        timeOffset = min(max(0, progress), 1) * (duration.nonnegativeFinite ?? 0)
    }
}

extension Spring {
    public func launchVelocity(from altitude: Double = 0, reaching height: Double) -> Double {
        let rise: Double =
            switch dampingRatio {
            case 1: 1
            case ..<1: acos(dampingRatio) / (1 - dampingRatio * dampingRatio).squareRoot()
            default: acosh(dampingRatio) / (dampingRatio * dampingRatio - 1).squareRoot()
            }
        let frequency = dampingRatio > 1 ? damping / (2 * mass * dampingRatio) : (stiffness / mass).squareRoot()
        let climbed = height > 0 ? min(1, abs(altitude / height)) : 1
        return height * frequency * exp(dampingRatio * rise) * (1 - climbed * climbed).squareRoot()
    }
}

extension View {
    public func motionKeyframes<Value: Sendable, Track: Keyframes<Value> & SendableMetatype>(
        initialValue: Value, trigger: some Equatable & SendableMetatype, fallback: Motion.Fallback = .cut, effect: @escaping @Sendable (EmptyVisualEffect, Value, GeometryProxy) -> some VisualEffect,
        @KeyframesBuilder<Value> keyframes: @escaping (Value) -> Track
    ) -> some View { modifier(MotionKeyframesModifier(trigger: trigger, initialValue: initialValue, fallback: fallback, effect: effect, keyframes: keyframes)) }

    public func motionKeyframes<Value: Sendable, Track: Keyframes<Value> & SendableMetatype>(
        initialValue: Value, while isActive: Bool, fallback: Motion.Fallback = .cut, effect: @escaping @Sendable (EmptyVisualEffect, Value, GeometryProxy) -> some VisualEffect,
        @KeyframesBuilder<Value> keyframes: @escaping (Value) -> Track
    ) -> some View { modifier(RepeatingKeyframesModifier(isActive: isActive, initialValue: initialValue, fallback: fallback, effect: effect, keyframes: keyframes)) }

    public func pulse(_ scale: CGFloat = 1.06, duration: TimeInterval = 0.28, delay: TimeInterval = 0, trigger: some Equatable & SendableMetatype) -> some View {
        motionKeyframes(initialValue: CGFloat(1), trigger: trigger) { view, scale, _ in
            view.scaleEffect(scale)
        } keyframes: { current in
            pulseTrack(scale, from: current, duration: duration, delay: delay)
        }
    }

    public func pulse(_ scale: CGFloat = 1.06, duration: TimeInterval = 0.28, delay: TimeInterval = 0, while isActive: Bool) -> some View {
        motionKeyframes(initialValue: CGFloat(1), while: isActive) { view, scale, _ in
            view.scaleEffect(scale)
        } keyframes: { current in
            pulseTrack(scale, from: current, duration: duration, delay: delay)
        }
    }

    public func swing(
        cycles: Int = 3, duration: TimeInterval = 0.32, delay: TimeInterval = 0, trigger: some Equatable & SendableMetatype,
        effect: @escaping @Sendable (EmptyVisualEffect, CGFloat, GeometryProxy) -> some VisualEffect
    ) -> some View { motionKeyframes(initialValue: CGFloat.zero, trigger: trigger, effect: effect) { current in swingTrack(from: current, cycles: cycles, duration: duration, delay: delay) } }

    public func swing(
        cycles: Int = 3, duration: TimeInterval = 0.32, delay: TimeInterval = 0, while isActive: Bool, effect: @escaping @Sendable (EmptyVisualEffect, CGFloat, GeometryProxy) -> some VisualEffect
    ) -> some View { motionKeyframes(initialValue: CGFloat.zero, while: isActive, effect: effect) { current in swingTrack(from: current, cycles: cycles, duration: duration, delay: delay) } }

    public func shake(_ amplitude: CGFloat = 6, cycles: Int = 3, duration: TimeInterval = 0.32, delay: TimeInterval = 0, trigger: some Equatable & SendableMetatype) -> some View {
        swing(cycles: cycles, duration: duration, delay: delay, trigger: trigger) { view, swing, _ in view.offset(x: amplitude * swing) }
    }

    public func jump(_ height: CGFloat = 24, squash limit: CGFloat = 0.2, spring: Spring = Spring(mass: 1, stiffness: 100, damping: 6.7), trigger: some Equatable & SendableMetatype) -> some View {
        motionKeyframes(initialValue: CGFloat.zero, trigger: trigger) { view, altitude, proxy in
            let length = pressedLength(under: -altitude, of: proxy.size.height, limit: limit)
            return view.scaleEffect(x: 1 / length, y: length, anchor: .bottom).offset(y: -max(0, altitude))
        } keyframes: { altitude in
            KeyframeTrack { SpringKeyframe(0, spring: spring, startVelocity: CGFloat(spring.launchVelocity(from: Double(altitude), reaching: Double(height)))) }
        }
    }

    public func spin(
        turns: Int = 1, about axis: (x: CGFloat, y: CGFloat, z: CGFloat) = (x: 0, y: 1, z: 0), perspective: CGFloat = 1 / 6, spring: Spring = .bouncy(duration: 0.9), trigger: some Equatable
    ) -> some View { modifier(SpinModifier(trigger: trigger, turns: turns, axis: axis, perspective: perspective, spring: spring)) }
}

func pressedLength(under depth: CGFloat, of height: CGFloat, limit: CGFloat) -> CGFloat {
    let length = Double(max(1, height))
    return CGFloat(1 - RubberBand(resistance: 1.0 / 3).offset(for: Double(max(0, depth)), dimension: Double(min(max(0, limit), 1)) * length) / length)
}

func pulseTrack(_ scale: CGFloat, from current: CGFloat, duration: TimeInterval, delay: TimeInterval) -> some Keyframes<CGFloat> & SendableMetatype {
    let half = (duration.nonnegativeFinite ?? 0) / 2
    return KeyframeTrack {
        held(current, for: delay)
        CubicKeyframe(scale, duration: half)
        CubicKeyframe(1, duration: half)
    }
}

func swingTrack(from current: CGFloat, cycles: Int, duration: TimeInterval, delay: TimeInterval) -> some Keyframes<CGFloat> & SendableMetatype {
    let duration = duration.nonnegativeFinite ?? 0
    let visible = Int(exactly: (duration * 60).rounded(.down)) ?? 0
    let swings = min(max(0, cycles), visible, Int.max / 2) * 2
    let swingDuration = duration / Double(swings + 1)
    return KeyframeTrack {
        held(current, for: delay)
        KeyframeTrackContentBuilder<CGFloat>.buildArray(
            (0..<swings).map { swing in CubicKeyframe((swing.isMultiple(of: 2) ? 1 : -1) * CGFloat(swings - swing) / CGFloat(swings), duration: swingDuration) })
        CubicKeyframe(0, duration: swingDuration)
    }
}

private func held(_ value: CGFloat, for delay: TimeInterval) -> some KeyframeTrackContent<CGFloat> {
    KeyframeTrackContentBuilder<CGFloat>.buildArray(delay.positiveFinite.map { [LinearKeyframe(value, duration: $0)] } ?? [])
}
