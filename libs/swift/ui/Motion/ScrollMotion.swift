public import AppKit
public import Foundation
public import QuartzCore
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct RubberBand: Equatable, Hashable, Sendable {
    public static let defaultResistance: Double = 0.075
    public static let standard = Self()

    public let resistance: Double

    public init(resistance: Double = Self.defaultResistance) {
        self.resistance = resistance.isFinite && resistance > 0 ? resistance : Self.defaultResistance
    }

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

    public var settlingDuration: TimeInterval {
        spring.settlingDuration(target: delta, epsilon: 0.1)
    }

    public func residual(at elapsed: TimeInterval) -> Double {
        guard delta != 0, elapsed.isFinite, elapsed < settlingDuration else { return 0 }
        guard elapsed > 0 else { return delta }
        return delta - spring.value(target: delta, time: elapsed)
    }

    @MainActor
    public func makeAdditiveAnimation(keyPath: String = "transform.translation.y", sampleCount: Int = 24) -> CAKeyframeAnimation {
        let duration = max(1.0 / 120.0, settlingDuration)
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
        let keyPath = axis == .vertical ? "transform.translation.y" : "transform.translation.x"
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

public struct FramePacerState: Equatable, Sendable {
    public static let tiers: [Int] = [120, 60, 40, 30, 24]

    public let alpha: Double
    public let beta: Double
    public let headroom: Double
    public private(set) var level: Double?
    public private(set) var trend: Double = 0
    public private(set) var currentTierHz: Int = 120
    private var hardwareTierHz: Int = 120

    public init(alpha: Double = 0.3, beta: Double = 0.15, headroom: Double = 0.85) {
        self.alpha = alpha.isFinite && alpha > 0 && alpha <= 1 ? alpha : 0.3
        self.beta = beta.isFinite && beta >= 0 && beta <= 1 ? beta : 0.15
        self.headroom = headroom.isFinite && headroom > 0 && headroom <= 1 ? headroom : 0.85
    }

    public func resolvedTierHz(for activity: RenderActivity) -> Int {
        switch activity.effectiveHz {
            case 0: 0
            case let cap?: Self.tiers.first { tier in tier <= cap && tier <= hardwareTierHz } ?? min(cap, hardwareTierHz)
            case nil: hardwareTierHz
        }
    }

    public mutating func syncActivity(_ activity: RenderActivity) -> Int {
        let resolved = resolvedTierHz(for: activity)
        currentTierHz = resolved
        return resolved
    }

    public mutating func recordFrame(duration: TimeInterval, activity: RenderActivity = .active) -> Int {
        guard !activity.isPaused else {
            currentTierHz = 0
            return 0
        }
        let clampedDuration = duration.isFinite && duration >= 0 ? duration : 0
        let (nextLevel, nextTrend): (Double, Double) =
            level.map { previous in
                let updatedLevel = alpha * clampedDuration + (1 - alpha) * (previous + trend)
                let updatedTrend = beta * (updatedLevel - previous) + (1 - beta) * trend
                return (updatedLevel, updatedTrend)
            } ?? (clampedDuration, 0)
        level = nextLevel
        trend = nextTrend
        let predicted = max(0, nextLevel + nextTrend)

        hardwareTierHz =
            Self.tiers.first { hz in
                predicted <= (1.0 / Double(hz)) * headroom
            } ?? (Self.tiers.last ?? 24)
        return syncActivity(activity)
    }

    public mutating func reset() {
        level = nil
        trend = 0
        hardwareTierHz = 120
        currentTierHz = 120
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class FramePacer {
    public typealias TickHandler = @MainActor (_ duration: TimeInterval, _ targetHz: Int) -> Void

    private var state: FramePacerState
    private var displayLink: CADisplayLink?
    private var target: DisplayLinkTarget?
    private let onTick: TickHandler
    public private(set) var activity: RenderActivity = .active

    public init(state: FramePacerState = FramePacerState(), onTick: @escaping TickHandler) {
        self.state = state
        self.onTick = onTick
    }

    isolated deinit {
        stop()
    }

    public var currentTierHz: Int { state.currentTierHz }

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
        target = proxy
        displayLink = link
        applyFrameRateRange(hz: state.syncActivity(activity))
        link.add(to: .main, forMode: .common)
    }

    public func updateActivity(_ activity: RenderActivity) {
        guard self.activity != activity else { return }
        self.activity = activity
        applyFrameRateRange(hz: state.syncActivity(activity))
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        target = nil
        state.reset()
        _ = state.syncActivity(activity)
    }

    private func step(_ link: CADisplayLink) {
        guard !activity.isPaused else {
            applyFrameRateRange(hz: 0)
            return
        }
        let frameDuration = max(0, link.targetTimestamp - link.timestamp)
        let tier = state.recordFrame(duration: frameDuration, activity: activity)
        applyFrameRateRange(hz: tier)
        onTick(frameDuration, tier)
    }

    private func applyFrameRateRange(hz: Int) {
        guard let displayLink else { return }
        displayLink.isPaused = hz <= 0 || activity.isPaused
        guard hz > 0 else { return }
        let minimum: Float = hz >= 120 ? 80 : Float(hz)
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: minimum, maximum: Float(hz), preferred: Float(hz))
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
