internal import CustomDump
internal import Foundation
internal import Interface
internal import QuartzCore
internal import SwiftUI
internal import Testing

// --- [CONSTANTS] -----------------------------------------------------------------------

private let resolveCases: [(MotionPolicy, MotionFallback, Bool, Animation?)] = [
    (.system, .cut, true, .bouncy), (.reduced, .fade, false, .smooth), (.reduced, .fade, true, nil), (.reduced, .cut, false, nil), (.disabled, .fade, false, nil)
]

// --- [COMPOSITION] ---------------------------------------------------------------------

@Suite struct MotionPolicyTests {
    @Test(arguments: resolveCases) func resolvesTrackingAndFallback(policy: MotionPolicy, fallback: MotionFallback, tracking: Bool, expected: Animation?) {
        let resolved = policy.resolve(.bouncy, fallback: fallback, isTracking: tracking, reducedAnimation: .smooth)
        expectNoDifference(resolved, expected)
    }

    @Test func aReducedCutPreventsNestedAnimation() {
        var transaction = Transaction(animation: .smooth)
        MotionPolicy.reduced.apply(to: &transaction, fallback: .cut)
        MotionPolicy.system.apply(to: &transaction, animation: .bouncy)
        expectNoDifference(transaction.animation, nil)
        #expect(transaction.disablesAnimations)
    }

    @Test(arguments: MotionPolicy.allCases) func respectsLockedTransactions(policy: MotionPolicy) {
        var locked = Transaction(animation: .smooth)
        locked.disablesAnimations = true
        locked.tracksVelocity = true
        policy.apply(to: &locked, animation: .bouncy)
        #expect(locked.disablesAnimations)
        expectNoDifference(locked.animation, .smooth)
        #expect(locked.tracksVelocity)
    }

    @Test func reductionReplacesOnlyExistingAnimations() {
        let scale = MotionScale(reducedDuration: 0.25)
        var transaction = Transaction(animation: .bouncy)
        transaction.tracksVelocity = true
        MotionPolicy.reduced.apply(to: &transaction, reducedAnimation: scale.reducedCrossfadeAnimation)
        expectNoDifference(transaction.animation, .timingCurve(.easeOut, duration: 0.25))
        #expect(transaction.tracksVelocity)
        #expect(!transaction.disablesAnimations)

        var immediate = Transaction(animation: nil)
        MotionPolicy.reduced.apply(to: &immediate)
        expectNoDifference(immediate.animation, nil)
        #expect(!immediate.disablesAnimations)
    }

    @Test func relativeVelocityFollowsTravelDirectionAndRejectsInvalidMotion() {
        expectNoDifference(MotionScale.relativeVelocity(gestureVelocity: 200, from: 120, to: 20), -2)
        expectNoDifference(MotionScale.relativeVelocity(gestureVelocity: 200, from: 50, to: 50), 0)
        expectNoDifference(MotionScale.relativeVelocity(gestureVelocity: .nan, from: 0, to: 100), 0)
    }

    @Test(arguments: [
        (RenderActivity.active, RenderActivity.throttled(hz: 0), RenderActivity.throttled(hz: 1)), (.throttled(hz: 60), .throttled(hz: 30), .throttled(hz: 30)), (.throttled(hz: 30), .paused, .paused)
    ]) func stricterActivityWinsInEitherOrder(first: RenderActivity, second: RenderActivity, expected: RenderActivity) {
        expectNoDifference(first.merged(with: second), expected)
        expectNoDifference(second.merged(with: first), expected)
    }

    @MainActor @Test func surfaceInteractionChannelClampsAndResets() {
        let channel = SurfaceInteractionChannel()
        channel.update(SurfaceInteraction(phase: .dragging, normalizedLocation: CGPoint(x: 1.5, y: -0.2), velocity: CGVector(dx: 24, dy: -12)))
        expectNoDifference(channel.current.normalizedLocation, CGPoint(x: 1, y: 0))
        #expect(channel.current.isPressed)

        channel.update(SurfaceInteraction(phase: .hovered, normalizedLocation: CGPoint(x: CGFloat.nan, y: .infinity), velocity: CGVector(dx: .nan, dy: -.infinity)))
        expectNoDifference(channel.current.normalizedLocation, CGPoint(x: 0.5, y: 0.5))
        expectNoDifference(channel.current.velocity, .zero)
        #expect(!channel.current.isPressed)
        channel.reset()
        expectNoDifference(channel.current, .idle)
    }

    @Test func rejectedTriggerDoesNotExtendCooldown() {
        var schedule = MotionEffectSchedule()
        let start = ContinuousClock.now
        let accepted = [0, 25, 50].map { schedule.acceptTrigger(at: start.advanced(by: .milliseconds($0)), cooldown: .milliseconds(50)) }
        expectNoDifference(accepted, [true, false, true])
    }

    @MainActor @Test func transitionAndCoreAnimationClampInvalidInputs() {
        let scaleFade = ScaleFadeTransition(scale: -1, blur: -4)
        expectNoDifference(scaleFade.scale, MotionScale.defaultScaleFadeFactor)
        expectNoDifference(scaleFade.blur, 0)
        expectNoDifference(SlideFadeTransition(edge: .leading, offset: .nan).offset, MotionScale.defaultSlideFadeOffset)

        let layer = CALayer()
        layer.scrub(progress: 1.5, duration: 2)
        expectNoDifference(layer.speed, 0)
        expectNoDifference(layer.timeOffset, 2)
        layer.scrub(progress: .nan, duration: 2)
        expectNoDifference(layer.timeOffset, 0)

        let keyframes = CAAnimation.keyframeSegments(keyPath: #keyPath(CALayer.opacity), values: [0.0, 1.0], keyTimes: [0.0, 1.0], duration: -0.5)
        let group = CAAnimation.subrangeGroup([keyframes], startOffset: .nan, duration: 0.4)
        expectNoDifference(keyframes.duration, 0)
        expectNoDifference(group.beginTime, 0)
        expectNoDifference(group.duration, 0.4)
    }
}
