public import AppKit
public import Foundation
public import QuartzCore
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct RubberBand: Equatable, Hashable, Sendable {
    // --- [STATE]

    public static let defaultResistance: Double = 0.075
    public static let standard = Self()

    public let resistance: Double

    public init(resistance: Double = Self.defaultResistance) {
        self.resistance = resistance.isFinite && resistance > 0 ? resistance : Self.defaultResistance
    }

    // --- [PROJECTION]

    public func offset(for overscroll: Double, dimension: Double) -> Double {
        guard overscroll.isFinite, dimension.isFinite, dimension > 0 else { return 0 }
        let magnitude = abs(overscroll)
        let displaced = (resistance * magnitude * dimension) / (dimension + resistance * magnitude)
        return overscroll < 0 ? -displaced : displaced
    }

    public func inverseOffset(for visualOffset: Double, dimension: Double) -> Double {
        guard visualOffset.isFinite, dimension.isFinite, dimension > 0 else { return 0 }
        let magnitude = min(abs(visualOffset), dimension.nextDown)
        let inverted = (magnitude * dimension) / (resistance * (dimension - magnitude))
        return visualOffset < 0 ? -inverted : inverted
    }

    public func derivative(at overscroll: Double, dimension: Double) -> Double {
        guard overscroll.isFinite, dimension.isFinite, dimension > 0 else { return 0 }
        let denominator = 1 + resistance * abs(overscroll) / dimension
        return resistance / denominator / denominator
    }

    public func clampedPoint(_ proposed: CGPoint, within limits: CGRect) -> CGPoint {
        guard proposed.x.isFinite, proposed.y.isFinite, !limits.isNull else { return proposed }
        let x = min(max(proposed.x, limits.minX), limits.maxX)
        let y = min(max(proposed.y, limits.minY), limits.maxY)
        return CGPoint(
            x: x + offset(for: proposed.x - x, dimension: limits.width),
            y: y + offset(for: proposed.y - y, dimension: limits.height),
        )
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

    public init(
        initialVelocity: Double,
        deceleration: Double = Self.defaultDeceleration,
        maxDuration: TimeInterval = Self.defaultMaxDuration,
    ) {
        self.initialVelocity = initialVelocity.isFinite ? initialVelocity : 0
        self.deceleration = deceleration.isFinite && deceleration > 0 ? deceleration : Self.defaultDeceleration
        self.maxDuration = maxDuration.isFinite && maxDuration > 0 ? maxDuration : Self.defaultMaxDuration
    }

    public var duration: TimeInterval {
        initialVelocity == 0 ? 0 : min(maxDuration, abs(initialVelocity) / deceleration)
    }

    public var totalOffset: Double {
        initialVelocity * duration / 4.0
    }

    public func sample(at elapsed: TimeInterval) -> Sample {
        let totalDuration = duration
        guard totalDuration > 0, elapsed.isFinite else {
            return Sample(offset: totalOffset, velocity: 0, isFinished: true)
        }
        guard elapsed > 0 else {
            return Sample(offset: 0, velocity: initialVelocity, isFinished: false)
        }
        guard elapsed < totalDuration else {
            return Sample(offset: totalOffset, velocity: 0, isFinished: true)
        }
        let remaining = 1.0 - elapsed / totalDuration
        let remainingCubed = remaining * remaining * remaining
        let remainingQuartic = remainingCubed * remaining
        return Sample(
            offset: totalOffset * (1.0 - remainingQuartic),
            velocity: initialVelocity * remainingCubed,
            isFinished: false,
        )
    }
}

public struct ResidualScrollCurve: Equatable, Hashable, Sendable {
    public let delta: Double
    public let spring: Spring

    public init(delta: Double, spring: Spring = .snappy) {
        self.delta = delta.isFinite ? delta : 0
        self.spring = spring
    }

    public var restDuration: TimeInterval {
        spring.settlingDuration(target: delta, epsilon: 0.1)
    }

    public func residual(at elapsed: TimeInterval) -> Double {
        guard delta != 0, elapsed.isFinite, elapsed < restDuration else { return 0 }
        guard elapsed > 0 else { return delta }
        return delta - spring.value(target: delta, time: elapsed)
    }

    @MainActor
    public func makeAdditiveAnimation(keyPath: String = "transform.translation.y", sampleCount: Int = 24) -> CAKeyframeAnimation {
        let duration = max(1.0 / 120.0, restDuration)
        let steps = max(2, sampleCount)
        let keyTimes = (0...steps).map { index in Double(index) / Double(steps) }
        let values = keyTimes.map { fraction in residual(at: fraction * duration) }
        let animation = CAAnimation.keyframeSegments(
            keyPath: keyPath,
            values: values,
            keyTimes: keyTimes,
            duration: duration,
        )
        animation.isAdditive = true
        animation.isRemovedOnCompletion = true
        return animation
    }

    @MainActor
    public static func applyAdditiveFold(
        to layer: CALayer,
        delta: CGFloat,
        axis: Axis = .vertical,
        spring: Spring = .snappy,
    ) {
        guard delta.isFinite, delta != 0 else { return }
        let keyPath =
            switch axis {
                case .vertical: "transform.translation.y"
                case .horizontal: "transform.translation.x"
            }
        let animation = Self(delta: delta, spring: spring).makeAdditiveAnimation(keyPath: keyPath)
        layer.add(animation, forKey: nil)
    }
}

public struct PixelStepAccumulator: Equatable, Sendable {
    public let stepSize: CGFloat
    public private(set) var remainder: CGFloat = 0

    public init?(stepSize: CGFloat) {
        guard stepSize.isFinite, stepSize > 0 else { return nil }
        self.stepSize = stepSize
    }

    public mutating func accumulate(_ delta: CGFloat) -> Int {
        guard delta.isFinite, delta != 0 else { return 0 }
        let reversed = (delta > 0 && remainder < 0) || (delta < 0 && remainder > 0)
        let carried = reversed ? 0 : remainder
        let total = carried + delta
        let steps = Int((total / stepSize).rounded(.towardZero))
        remainder = total - CGFloat(steps) * stepSize
        return steps
    }

    public mutating func reset() {
        remainder = 0
    }
}

public struct PixelStepAction: Sendable {
    public private(set) var accumulator: PixelStepAccumulator
    public let perform: @MainActor @Sendable (Int) -> Void

    public init?(stepSize: CGFloat, perform: @escaping @MainActor @Sendable (Int) -> Void) {
        guard let accumulator = PixelStepAccumulator(stepSize: stepSize) else { return nil }
        self.accumulator = accumulator
        self.perform = perform
    }

    @MainActor
    @discardableResult
    public mutating func receive(_ delta: CGFloat) -> Int {
        let steps = accumulator.accumulate(delta)
        guard steps != 0 else { return 0 }
        perform(steps)
        return steps
    }

    public mutating func reset() {
        accumulator.reset()
    }
}

public struct FrameTick: Equatable, Sendable {
    public let timestamp: TimeInterval
    public let targetTimestamp: TimeInterval
    public let duration: TimeInterval
    public let elapsed: TimeInterval
    public let targetHz: Int

    public init(
        timestamp: TimeInterval,
        targetTimestamp: TimeInterval,
        duration: TimeInterval,
        elapsed: TimeInterval,
        targetHz: Int,
    ) {
        self.timestamp = timestamp
        self.targetTimestamp = targetTimestamp
        self.duration = duration
        self.elapsed = elapsed
        self.targetHz = targetHz
    }
}

public struct FramePacerState: Equatable, Sendable {
    // --- [STATE]

    public private(set) var activity: RenderActivity
    public private(set) var preferredFrameRateRange: CAFrameRateRange?
    public private(set) var isPaused: Bool
    public private(set) var elapsed: TimeInterval = 0
    private var previousTarget: TimeInterval?

    public init(
        activity: RenderActivity = .active,
        preferredFrameRateRange: CAFrameRateRange? = nil,
        isPaused: Bool = false,
    ) {
        self.activity = activity
        self.preferredFrameRateRange = preferredFrameRateRange
        self.isPaused = isPaused
    }

    public var isEffectivelyPaused: Bool {
        activity.isPaused || isPaused
    }

    public var frameRateRange: CAFrameRateRange? {
        switch activity.effectiveHz {
            case nil: preferredFrameRateRange ?? CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            case 0: nil
            case let hz?: CAFrameRateRange(minimum: Float(hz), maximum: Float(hz), preferred: Float(hz))
        }
    }

    // --- [TIMING]

    public mutating func updateActivity(_ activity: RenderActivity) {
        self.activity = activity
        previousTarget = isEffectivelyPaused ? nil : previousTarget
    }

    public mutating func setPaused(_ paused: Bool) {
        isPaused = paused
        previousTarget = isEffectivelyPaused ? nil : previousTarget
    }

    public mutating func updatePreferredFrameRateRange(_ range: CAFrameRateRange?) {
        preferredFrameRateRange = range
    }

    public mutating func recordFrame(timestamp: TimeInterval, targetTimestamp: TimeInterval) -> FrameTick? {
        guard !isEffectivelyPaused, timestamp.isFinite, targetTimestamp.isFinite else { return nil }
        let previous = previousTarget ?? timestamp
        guard targetTimestamp >= previous else { return nil }
        let duration = targetTimestamp - previous
        elapsed += duration
        previousTarget = targetTimestamp
        let targetHz =
            frameRateRange.map { (range: CAFrameRateRange) -> Int in
                let resolved: Float = range.preferred ?? range.maximum
                return max(1, Int(resolved.rounded()))
            } ?? 0
        return FrameTick(
            timestamp: timestamp,
            targetTimestamp: targetTimestamp,
            duration: duration,
            elapsed: elapsed,
            targetHz: targetHz,
        )
    }

    public mutating func reset() {
        elapsed = 0
        previousTarget = nil
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class FramePacer {
    // --- [TYPES]

    public typealias TickHandler = @MainActor (FrameTick) -> Void

    // --- [STATE]

    private var state: FramePacerState
    private var displayLink: CADisplayLink?
    private let onTick: TickHandler

    public var activity: RenderActivity { state.activity }

    public var isAttached: Bool { displayLink != nil }

    public var isPaused: Bool {
        get { state.isEffectivelyPaused }
        set {
            guard state.isPaused != newValue else { return }
            state.setPaused(newValue)
            applyActivity()
        }
    }

    public var preferredFrameRateRange: CAFrameRateRange? {
        get { state.preferredFrameRateRange }
        set {
            guard state.preferredFrameRateRange != newValue else { return }
            state.updatePreferredFrameRateRange(newValue)
            applyActivity()
        }
    }

    public init(state: FramePacerState, onTick: @escaping TickHandler) {
        self.state = state
        self.onTick = onTick
    }

    public convenience init(
        activity: RenderActivity = .active,
        preferredFrameRateRange: CAFrameRateRange? = nil,
        isPaused: Bool = false,
        onTick: @escaping TickHandler,
    ) {
        self.init(
            state: FramePacerState(
                activity: activity,
                preferredFrameRateRange: preferredFrameRateRange,
                isPaused: isPaused,
            ),
            onTick: onTick,
        )
    }

    isolated deinit {
        stop()
    }

    // --- [LIFECYCLE]

    public func attach(to view: NSView) {
        install { proxy, selector in
            view.displayLink(target: proxy, selector: selector)
        }
    }

    public func attach(to screen: NSScreen) {
        install { proxy, selector in
            screen.displayLink(target: proxy, selector: selector)
        }
    }

    private func install(_ makeLink: (DisplayLinkTarget, Selector) -> CADisplayLink) {
        stop()
        let proxy = DisplayLinkTarget { [weak self] link in
            self?.step(link)
        }
        let link = makeLink(proxy, #selector(DisplayLinkTarget.handle(_:)))
        displayLink = link
        applyActivity()
        link.add(to: .main, forMode: .common)
    }

    public func updateActivity(_ activity: RenderActivity) {
        guard self.activity != activity else { return }
        state.updateActivity(activity)
        applyActivity()
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        state.reset()
    }

    // --- [CADENCE]

    private func step(_ link: CADisplayLink) {
        guard let tick = state.recordFrame(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp) else { return }
        onTick(tick)
    }

    private func applyActivity() {
        guard let displayLink else { return }
        displayLink.isPaused = state.isEffectivelyPaused
        if let range = state.frameRateRange { displayLink.preferredFrameRateRange = range }
    }
}

@MainActor
private final class DisplayLinkTarget: NSObject {
    private let handler: @MainActor (CADisplayLink) -> Void

    init(handler: @escaping @MainActor (CADisplayLink) -> Void) {
        self.handler = handler
    }

    @objc func handle(_ link: CADisplayLink) {
        handler(link)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func motionScrollTransition(
        _ configuration: ScrollTransitionConfiguration = .interactive,
        axis: Axis? = nil,
        reduced: MotionFallback = .fade,
        transition: @escaping @Sendable (EmptyVisualEffect, ScrollTransitionPhase, MotionPolicy) -> some VisualEffect,
    ) -> some View {
        modifier(
            MotionScrollTransitionModifier(
                configuration: configuration,
                axis: axis,
                fallback: reduced,
                transition: transition,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionScrollTransitionModifier<ResultEffect: VisualEffect>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let configuration: ScrollTransitionConfiguration
    let axis: Axis?
    let fallback: MotionFallback
    let transition: @Sendable (EmptyVisualEffect, ScrollTransitionPhase, MotionPolicy) -> ResultEffect

    func body(content: Content) -> some View {
        let resolvedPolicy = policy.effectivePolicy(for: fallback)
        let capturedTransition = transition
        content.scrollTransition(configuration, axis: axis) { effect, phase in
            capturedTransition(effect, phase, resolvedPolicy)
        }
    }
}
