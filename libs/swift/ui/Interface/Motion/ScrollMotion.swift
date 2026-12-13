public import AppKit
internal import Desktop
public import Foundation
public import QuartzCore
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct RubberBand: Equatable, Hashable, Sendable {
    // --- [STATE]

    public static let defaultResistance: Double = 0.075
    public static let standard = Self()

    public let resistance: Double

    public init(resistance: Double = Self.defaultResistance) { self.resistance = resistance.isFinite && resistance > 0 ? resistance : Self.defaultResistance }

    // --- [PROJECTION]

    public func offset(for overscroll: Double, dimension: Double) -> Double {
        let scaled = resistance * abs(overscroll)
        let low = min(scaled, dimension)
        let high = max(scaled, dimension)
        let displacement = min(dimension.nextDown, low / (1 + low / high))
        return overscroll.isFinite && dimension.isFinite && dimension > 0 ? copysign(displacement, overscroll) : 0
    }

    public func inverseOffset(for visualOffset: Double, dimension: Double) -> Double {
        let magnitude = min(abs(visualOffset), dimension.nextDown)
        let inverse = (magnitude / resistance) / ((dimension - magnitude) / dimension)
        return visualOffset.isFinite && dimension.isFinite && dimension > 0 ? copysign(min(inverse, .greatestFiniteMagnitude), visualOffset) : 0
    }

    public func derivative(at overscroll: Double, dimension: Double) -> Double {
        let denominator = 1 + resistance * abs(overscroll) / dimension
        return overscroll.isFinite && dimension.isFinite && dimension > 0 ? resistance / denominator / denominator : 0
    }

    public func clampedOffset(_ proposed: Double, within limits: ClosedRange<Double>, dimension: Double) -> Double {
        let boundary = min(max(proposed, limits.lowerBound), limits.upperBound)
        return proposed.isFinite ? boundary + offset(for: proposed - boundary, dimension: dimension) : proposed
    }

    public func clampedPoint(_ proposed: CGPoint, within limits: CGRect) -> CGPoint {
        proposed.isFinite && !limits.isNull
            ? CGPoint(
                x: clampedOffset(proposed.x, within: limits.minX...limits.maxX, dimension: limits.width), y: clampedOffset(proposed.y, within: limits.minY...limits.maxY, dimension: limits.height))
            : proposed
    }
}

public struct QuarticMomentum: Equatable, Hashable, Sendable {
    public struct Sample: Equatable, Sendable {
        public let offset: Double
        public let velocity: Double
        public let isFinished: Bool
    }

    public static let defaultDeceleration: Double = 1000.0
    public static let defaultMaxDuration: TimeInterval = 2.0

    public let initialVelocity: Double
    public let deceleration: Double
    public let maxDuration: TimeInterval

    public init(initialVelocity: Double, deceleration: Double = Self.defaultDeceleration, maxDuration: TimeInterval = Self.defaultMaxDuration) {
        self.initialVelocity = initialVelocity.isFinite ? initialVelocity : 0
        self.deceleration = deceleration.isFinite && deceleration > 0 ? deceleration : Self.defaultDeceleration
        self.maxDuration = maxDuration.isFinite && maxDuration > 0 ? maxDuration : Self.defaultMaxDuration
    }

    public var duration: TimeInterval { initialVelocity == 0 ? 0 : min(maxDuration, abs(initialVelocity) / deceleration) }

    public var totalOffset: Double { initialVelocity * (duration / 4) }

    public func sample(at elapsed: TimeInterval) -> Sample {
        let totalDuration = duration
        return switch elapsed {
        case ...0 where totalDuration > 0 && elapsed.isFinite: Sample(offset: 0, velocity: initialVelocity, isFinished: false)
        case 0..<totalDuration:
            {
                let progress = elapsed / totalDuration
                let remaining = 1 - progress
                let squared = remaining * remaining
                let offset = totalOffset * progress * (1 + remaining) * (1 + squared)
                return Sample(offset: offset, velocity: initialVelocity * squared * remaining, isFinished: false)
            }()
        default: Sample(offset: totalOffset, velocity: 0, isFinished: true)
        }
    }
}

public struct ResidualScrollCurve: Hashable, Sendable {
    private static let animationKeyPrefix = "scroll."

    public let restDuration: TimeInterval

    private let delta: Double
    private let initialVelocity: Double
    private let spring: Spring

    public init(delta: Double, spring: Spring = .snappy, restEpsilon: Double = 0.1, initialVelocity: Double = 0) {
        self.delta = delta.isFinite ? delta : 0
        self.initialVelocity = initialVelocity.isFinite ? initialVelocity : 0
        self.spring = spring
        restDuration = spring.settlingDuration(target: -self.delta, initialVelocity: self.initialVelocity, epsilon: restEpsilon.isFinite && restEpsilon > 0 ? restEpsilon : 0.1)
    }

    public func residual(at elapsed: TimeInterval) -> Double {
        switch elapsed {
        case ...0 where elapsed.isFinite: delta
        case 0... where elapsed.isFinite && elapsed < restDuration: delta + spring.value(target: -delta, initialVelocity: initialVelocity, time: elapsed)
        default: 0
        }
    }

    @MainActor package func makeAdditiveAnimation(keyPath: String = "transform.translation.y", sampleCount: Int = 24) -> CAKeyframeAnimation {
        let duration = [restDuration, spring.duration, spring.response].first { $0.isFinite && $0 >= 0 } ?? 0
        let steps = max(2, sampleCount)
        let keyTimes = (0...steps).map { index in Double(index) / Double(steps) }
        let values = keyTimes.dropLast().map { fraction in residual(at: fraction * duration) } + [0]
        let animation = CAAnimation.keyframeSegments(keyPath: keyPath, values: values, keyTimes: keyTimes, duration: duration)
        animation.isAdditive = true
        return animation
    }

    @MainActor static func applyAdditiveFold(to layer: CALayer, delta: CGFloat, axis: Axis = .vertical, spring: Spring = .snappy) {
        switch delta {
        case _ where delta.isFinite && delta != 0:
            let keyPath = layerPath(for: axis)
            let key = animationKeyPrefix + keyPath
            let now = layer.convertTime(CACurrentMediaTime(), from: nil)
            let previous = layer.animation(forKey: key) as? CAKeyframeAnimation
            let sample = previous.flatMap { animation -> (offset: Double, velocity: Double)? in
                let elapsed = max(0, now - animation.beginTime)
                let values = animation.values as? [Double] ?? []
                let last = values.count - 1
                let progress = elapsed / animation.duration
                return switch (last, progress) {
                case (1..., 0..<1):
                    {
                        let phase = progress * Double(last)
                        let index = min(Int(phase), last - 1)
                        let delta = values[index + 1] - values[index]
                        return (values[index] + delta * (phase - Double(index)), delta * Double(last) / animation.duration)
                    }()
                default: nil
                }
            }
            let curve = Self(delta: delta + (sample?.offset ?? 0), spring: spring, initialVelocity: sample?.velocity ?? 0)
            let animation = curve.makeAdditiveAnimation(keyPath: keyPath)
            animation.beginTime = now
            layer.add(animation, forKey: key)
        default: break
        }
    }

    @MainActor static func removeAdditiveFolds(from layer: CALayer) { Axis.allCases.forEach { axis in layer.removeAnimation(forKey: animationKeyPrefix + layerPath(for: axis)) } }

    private static func layerPath(for axis: Axis) -> String {
        switch axis {
        case .horizontal: "transform.translation.x"
        case .vertical: "transform.translation.y"
        }
    }
}

public struct PixelStepAccumulator: Equatable, Sendable {
    public let stepSize: CGFloat
    public private(set) var remainder: CGFloat = 0

    public init?(stepSize: CGFloat) {
        switch stepSize {
        case 0... where stepSize > 0 && stepSize.isFinite: self.stepSize = stepSize
        default: return nil
        }
    }

    public mutating func accumulate(_ delta: CGFloat) -> Int {
        switch delta {
        case 0: return 0
        case _ where delta.isFinite:
            let carried = delta.sign == remainder.sign ? remainder : 0
            let total = carried + delta
            let steps = (total / stepSize).rounded(.towardZero)
            let bounded = Int(exactly: steps) ?? (steps < 0 ? .min : .max)
            remainder = (total.isFinite ? total : delta).truncatingRemainder(dividingBy: stepSize)
            return bounded
        default: return 0
        }
    }

    public mutating func reset() { remainder = 0 }
}

public struct PixelStepAction: Sendable {
    public private(set) var accumulator: PixelStepAccumulator
    public let perform: @MainActor @Sendable (Int) -> Void

    public init?(stepSize: CGFloat, perform: @escaping @MainActor @Sendable (Int) -> Void) {
        switch PixelStepAccumulator(stepSize: stepSize) {
        case let accumulator?:
            self.accumulator = accumulator
            self.perform = perform
        case nil: return nil
        }
    }

    @MainActor @discardableResult public mutating func receive(_ delta: CGFloat) -> Int {
        let steps = accumulator.accumulate(delta)
        switch steps {
        case 0: break
        default: perform(steps)
        }
        return steps
    }

    public mutating func reset() { accumulator.reset() }
}

public struct FrameTick: Equatable, Sendable {
    public let timestamp: TimeInterval
    public let targetTimestamp: TimeInterval
    public let duration: TimeInterval
    public let elapsed: TimeInterval
    public let targetHz: Int

    public init(timestamp: TimeInterval, targetTimestamp: TimeInterval, duration: TimeInterval, elapsed: TimeInterval, targetHz: Int) {
        self.timestamp = timestamp
        self.targetTimestamp = targetTimestamp
        self.duration = duration
        self.elapsed = elapsed
        self.targetHz = targetHz
    }
}

package struct FramePacerState: Equatable, Sendable {
    // --- [STATE]

    package private(set) var activity: RenderActivity
    private(set) var preferredFrameRateRange: CAFrameRateRange?
    private(set) var isPaused: Bool
    package private(set) var elapsed: TimeInterval = 0
    private var previousTarget: TimeInterval?

    package init(activity: RenderActivity = .active, preferredFrameRateRange: CAFrameRateRange? = nil, isPaused: Bool = false) {
        self.activity = activity
        self.preferredFrameRateRange = preferredFrameRateRange
        self.isPaused = isPaused
    }

    package var isEffectivelyPaused: Bool { activity.isPaused || isPaused }

    package var frameRateRange: CAFrameRateRange? {
        switch activity.effectiveHz {
        case nil: preferredFrameRateRange
        case 0: nil
        case let hz?: CAFrameRateRange(minimum: Float(hz), maximum: Float(hz), preferred: Float(hz))
        }
    }

    // --- [TIMING]

    package mutating func updateActivity(_ activity: RenderActivity) {
        self.activity = activity
        previousTarget = isEffectivelyPaused ? nil : previousTarget
    }

    package mutating func setPaused(_ paused: Bool) {
        isPaused = paused
        previousTarget = isEffectivelyPaused ? nil : previousTarget
    }

    package mutating func updatePreferredFrameRateRange(_ range: CAFrameRateRange?) { preferredFrameRateRange = range }

    package mutating func recordFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) -> FrameTick? {
        let previous = previousTarget ?? timestamp
        let duration = targetTimestamp - previous
        switch duration {
        case 0... where !isEffectivelyPaused && timestamp.isFinite && targetTimestamp > timestamp && duration.isFinite && duration > 0 && (elapsed + duration).isFinite:
            elapsed += duration
            previousTarget = targetTimestamp
            let requested = frameRateRange.map { Double($0.preferred ?? $0.maximum) } ?? 0
            let cadence = requested > 0 ? requested : 1 / (targetTimestamp - timestamp)
            let targetHz = Int(exactly: cadence.rounded()) ?? .max
            return FrameTick(timestamp: timestamp, targetTimestamp: targetTimestamp, duration: duration, elapsed: elapsed, targetHz: targetHz)
        default: return nil
        }
    }

    package mutating func reset() {
        elapsed = 0
        previousTarget = nil
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class FramePacer {
    // --- [STATE]

    private var state: FramePacerState
    private var displayLink: CADisplayLink?
    private let onTick: @MainActor (FrameTick) -> Void

    public var activity: RenderActivity { state.activity }

    public var isAttached: Bool { displayLink != nil }

    public var isPaused: Bool {
        get { state.isEffectivelyPaused }
        set {
            state.setPaused(newValue)
            applyActivity()
        }
    }

    public var preferredFrameRateRange: CAFrameRateRange? {
        get { state.preferredFrameRateRange }
        set {
            state.updatePreferredFrameRateRange(newValue)
            applyActivity()
        }
    }

    public init(activity: RenderActivity = .active, preferredFrameRateRange: CAFrameRateRange? = nil, isPaused: Bool = false, onTick: @escaping @MainActor (FrameTick) -> Void) {
        state = FramePacerState(activity: activity, preferredFrameRateRange: preferredFrameRateRange, isPaused: isPaused)
        self.onTick = onTick
    }

    isolated deinit { stop() }

    // --- [LIFECYCLE]

    public func attach(to view: NSView) { install { proxy, selector in view.displayLink(target: proxy, selector: selector) } }

    public func attach(to screen: NSScreen) { install { proxy, selector in screen.displayLink(target: proxy, selector: selector) } }

    private func install(_ makeLink: (DisplayLinkTarget, Selector) -> CADisplayLink) {
        stop()
        let proxy = DisplayLinkTarget { [weak self] link in self?.receiveFrame(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp) }
        let link = makeLink(proxy, #selector(DisplayLinkTarget.handle(_:)))
        displayLink = link
        applyActivity()
        link.add(to: .main, forMode: .common)
    }

    public func updateActivity(_ activity: RenderActivity) {
        state.updateActivity(activity)
        applyActivity()
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        state.reset()
    }

    // --- [CADENCE]

    public func receiveFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) {
        switch state.recordFrame(timestamp: timestamp, targetTimestamp: targetTimestamp) {
        case let tick?: onTick(tick)
        case nil: break
        }
    }

    private func applyActivity() {
        switch displayLink {
        case let link?:
            link.isPaused = state.isEffectivelyPaused
            link.preferredFrameRateRange = state.frameRateRange ?? .default
        case nil: break
        }
    }
}

@MainActor private final class DisplayLinkTarget: NSObject {
    private let handler: @MainActor (CADisplayLink) -> Void

    init(handler: @escaping @MainActor (CADisplayLink) -> Void) { self.handler = handler }

    @objc func handle(_ link: CADisplayLink) { handler(link) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func motionScrollTransition(
        _ configuration: ScrollTransitionConfiguration = .interactive, axis: Axis? = nil, reduced: MotionFallback = .fade,
        transition: @escaping @Sendable (EmptyVisualEffect, ScrollTransitionPhase) -> some VisualEffect
    ) -> some View { modifier(MotionScrollTransitionModifier(configuration: configuration, axis: axis, fallback: reduced, transition: transition)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionScrollTransitionModifier<ResultEffect: VisualEffect>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let configuration: ScrollTransitionConfiguration
    let axis: Axis?
    let fallback: MotionFallback
    let transition: @Sendable (EmptyVisualEffect, ScrollTransitionPhase) -> ResultEffect

    func body(content: Content) -> some View {
        switch policy.effectivePolicy(for: fallback) {
        case .system: content.scrollTransition(configuration, axis: axis, transition: transition)
        case .reduced: content.scrollTransition(.interactive, axis: axis) { effect, phase in effect.opacity(1 - abs(phase.value)) }
        case .disabled: content
        }
    }
}
