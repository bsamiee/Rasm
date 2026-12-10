internal import Foundation
internal import Motion
internal import QuartzCore
internal import SwiftUI
internal import Testing

// --- [CONSTANTS] -----------------------------------------------------------------------

private let resolveCases: [(policy: MotionPolicy, fallback: MotionFallback, isTracking: Bool, expected: Animation?)] = [
    (.system, .fade, false, .bouncy),
    (.system, .cut, false, .bouncy),
    (.reduced, .fade, false, MotionScale.reducedCrossfade),
    (.reduced, .fade, true, nil),
    (.reduced, .cut, false, nil),
    (.disabled, .fade, false, nil),
    (.disabled, .cut, true, nil),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct MotionPolicyTests {
    @Test
    func policyOrderingReflectsRestrictivenessLattice() {
        let sorted = [MotionPolicy.disabled, .system, .reduced].sorted()
        let matchesOrder = sorted == [.system, .reduced, .disabled]
        let reducedBeatsSystem = max(MotionPolicy.system, .reduced) == .reduced
        let disabledBeatsReduced = max(MotionPolicy.reduced, .disabled) == .disabled
        let systemPermitsSpatial = MotionPolicy.system.permits(spatial: true)
        let reducedBlocksSpatialPermitsCrossfade = !MotionPolicy.reduced.permits(spatial: true) && MotionPolicy.reduced.permits(spatial: false)
        let disabledBlocksAll = !MotionPolicy.disabled.permits(spatial: true) && !MotionPolicy.disabled.permits(spatial: false)
        #expect(matchesOrder)
        #expect(reducedBeatsSystem)
        #expect(disabledBeatsReduced)
        #expect(systemPermitsSpatial)
        #expect(reducedBlocksSpatialPermitsCrossfade)
        #expect(disabledBlocksAll)
    }

    @Test(arguments: resolveCases)
    func resolveSelectsCrossfadeForReducedAndPreservesTracking(
        policy: MotionPolicy,
        fallback: MotionFallback,
        isTracking: Bool,
        expected: Animation?,
    ) {
        let resolved = policy.resolve(.bouncy, fallback: fallback, isTracking: isTracking)
        let matchesExpectation = resolved == expected
        #expect(matchesExpectation)
    }

    @Test
    func effectivePolicyCollapsesReducedCutToDisabled() {
        let systemFade = MotionPolicy.system.effectivePolicy(for: .fade) == .system
        let systemCut = MotionPolicy.system.effectivePolicy(for: .cut) == .system
        let reducedFade = MotionPolicy.reduced.effectivePolicy(for: .fade) == .reduced
        let reducedCut = MotionPolicy.reduced.effectivePolicy(for: .cut) == .disabled
        let disabledFade = MotionPolicy.disabled.effectivePolicy(for: .fade) == .disabled
        #expect(systemFade)
        #expect(systemCut)
        #expect(reducedFade)
        #expect(reducedCut)
        #expect(disabledFade)
    }

    @Test
    func applyRespectsDisablesAnimationsAndDisabledPolicy() {
        var locked = Transaction(animation: .smooth)
        locked.disablesAnimations = true
        locked.tracksVelocity = true
        MotionPolicy.system.apply(to: &locked, animation: .bouncy)
        MotionPolicy.disabled.apply(to: &locked)
        let keptDisabled = locked.disablesAnimations
        let keptSmooth = locked.animation == .smooth
        let keptTracking = locked.tracksVelocity
        #expect(keptDisabled)
        #expect(keptSmooth)
        #expect(keptTracking)

        var reduced = Transaction(animation: .bouncy)
        reduced.tracksVelocity = true
        let scale = MotionScale(reducedDuration: 0.25)
        MotionPolicy.reduced.apply(to: &reduced, reducedAnimation: scale.reducedCrossfadeAnimation)
        let reducedStillAnimates = !reduced.disablesAnimations
        let reducedUsesCrossfade = reduced.animation == .timingCurve(.easeOut, duration: 0.25)
        let reducedTracksVelocity = reduced.tracksVelocity
        #expect(reducedStillAnimates)
        #expect(reducedUsesCrossfade)
        #expect(reducedTracksVelocity)

        var immediate = Transaction(animation: nil)
        immediate.tracksVelocity = true
        MotionPolicy.reduced.apply(to: &immediate, reducedAnimation: scale.reducedCrossfadeAnimation)
        let remainsImmediate = immediate.animation == nil && !immediate.disablesAnimations
        let immediateTracksVelocity = immediate.tracksVelocity
        #expect(remainsImmediate)
        #expect(immediateTracksVelocity)

        var disabled = Transaction(animation: .bouncy)
        disabled.tracksVelocity = true
        MotionPolicy.disabled.apply(to: &disabled, animation: .smooth)
        let disabledMarked = disabled.disablesAnimations
        let disabledCleared = disabled.animation == nil
        let disabledTracksVelocity = disabled.tracksVelocity
        #expect(disabledMarked)
        #expect(disabledCleared)
        #expect(disabledTracksVelocity)
    }

    @Test
    func motionScaleReducedDurationAndTokensArePositiveAndOrdered() {
        let positiveReduced = MotionScale.reducedDuration > 0
        #expect(positiveReduced)
        let scale = MotionScale.standard
        let instantIsNil = scale.spring(for: .instant) == nil
        #expect(instantIsNil)
        let durations = [MotionScale.Token.micro, .snappy, .smooth, .gentle].compactMap { token in
            scale.spring(for: token)?.duration
        }
        let hasFourTokens = durations.count == 4
        #expect(hasFourTokens)
        let strictlyIncreasing = zip(durations, durations.dropFirst()).allSatisfy { lhs, rhs in lhs < rhs }
        #expect(strictlyIncreasing)

        let customScale = MotionScale(reducedDuration: 0.25)
        let customCrossfade = customScale.animation(for: .snappy, policy: .reduced, fallback: .fade)
        let usesCustomCrossfade = customCrossfade == customScale.reducedCrossfadeAnimation
        #expect(usesCustomCrossfade)

        let normalizedVelocity = MotionScale.relativeVelocity(gestureVelocity: 200, from: 20, to: 120)
        let expectedVelocity = abs(normalizedVelocity - 2.0) < 1e-12
        let zeroDistanceVelocity = MotionScale.relativeVelocity(gestureVelocity: 200, from: 50, to: 50) == 0
        let nanVelocity = MotionScale.relativeVelocity(gestureVelocity: .nan, from: 0, to: 100) == 0
        #expect(expectedVelocity)
        #expect(zeroDistanceVelocity)
        #expect(nanVelocity)
    }

    @Test
    func renderActivityMergeSelectsStrictestActivity() {
        let activeMerged = RenderActivity.active.merged(with: .active) == .active
        let throttled60 = RenderActivity.active.merged(with: .throttled(hz: 60)) == .throttled(hz: 60)
        let throttled30 = RenderActivity.throttled(hz: 60).merged(with: .throttled(hz: 30)) == .throttled(hz: 30)
        let pausedWins = RenderActivity.throttled(hz: 30).merged(with: .paused) == .paused
        let clampedZeroHz = RenderActivity.throttled(hz: 0).effectiveHz == 1 && RenderActivity.throttled(hz: 0).frameInterval == 1.0
        let activeMetrics = RenderActivity.active.effectiveHz == nil && RenderActivity.active.frameInterval == nil
        let pausedMetrics = RenderActivity.paused.isPaused && RenderActivity.paused.effectiveHz == 0 && RenderActivity.paused.frameInterval == nil
        let interval40 = RenderActivity.throttled(hz: 40).frameInterval == 1.0 / 40.0
        #expect(activeMerged)
        #expect(throttled60)
        #expect(throttled30)
        #expect(pausedWins)
        #expect(clampedZeroHz)
        #expect(activeMetrics)
        #expect(pausedMetrics)
        #expect(interval40)
    }

    @MainActor
    @Test
    func surfaceInteractionChannelClampsAndResets() {
        let channel = SurfaceInteractionChannel()
        let startsIdle = channel.current == .idle
        #expect(startsIdle)
        let outOfBounds = SurfaceInteraction(
            phase: .dragging,
            normalizedLocation: CGPoint(x: 1.5, y: -0.2),
            velocity: CGVector(dx: 24, dy: -12),
        )
        channel.update(outOfBounds)
        let isDragging = channel.current.phase == .dragging
        let clampedLocation = channel.current.normalizedLocation == CGPoint(x: 1, y: 0)
        let isPressed = channel.current.isPressed
        #expect(isDragging)
        #expect(clampedLocation)
        #expect(isPressed)

        let nonFinite = SurfaceInteraction(
            phase: .hovered,
            normalizedLocation: CGPoint(x: CGFloat.nan, y: .infinity),
            velocity: CGVector(dx: .nan, dy: -.infinity),
        )
        channel.update(nonFinite)
        let centerFallback = channel.current.normalizedLocation == CGPoint(x: 0.5, y: 0.5)
        let zeroVelocityFallback = channel.current.velocity == .zero
        let isHovered = channel.current.isHovered
        #expect(centerFallback)
        #expect(zeroVelocityFallback)
        #expect(isHovered)

        channel.reset()
        let resetToIdle = channel.current == .idle
        let inactive = !channel.current.isActive
        #expect(resetToIdle)
        #expect(inactive)
    }

    @Test
    func motionEffectScheduleSuppressesWithinCooldown() {
        var schedule = MotionEffectSchedule()
        let t0 = ContinuousClock.now
        let acceptedFirst = schedule.acceptTrigger(at: t0, cooldown: .milliseconds(50))
        let suppressedMidCooldown = !schedule.acceptTrigger(at: t0.advanced(by: .milliseconds(25)), cooldown: .milliseconds(50))
        let acceptedAfterCooldown = schedule.acceptTrigger(at: t0.advanced(by: .milliseconds(50)), cooldown: .milliseconds(50))
        #expect(acceptedFirst)
        #expect(suppressedMidCooldown)
        #expect(acceptedAfterCooldown)
    }

    @MainActor
    @Test
    func transitionAndCoreAnimationClampInvalidInputs() {
        let scaleFade = ScaleFadeTransition(scale: -1, blur: -4)
        let slideFade = SlideFadeTransition(edge: .leading, offset: .nan)
        let scaleClamped = scaleFade.scale == 0.92 && scaleFade.blur == 0
        let slideClamped = slideFade.offset == 16
        #expect(scaleClamped)
        #expect(slideClamped)

        let layer = CALayer()
        layer.scrub(progress: 1.5, duration: 2.0)
        let speedFrozen = layer.speed == 0
        let scrubbedToEnd = layer.timeOffset == 2.0
        #expect(speedFrozen)
        #expect(scrubbedToEnd)

        layer.scrub(progress: .nan, duration: 2.0)
        let scrubbedZeroOnNaN = layer.timeOffset == 0
        #expect(scrubbedZeroOnNaN)

        let keyframes = CAAnimation.keyframeSegments(keyPath: "opacity", values: [0.0, 1.0], keyTimes: [0.0, 1.0], duration: -0.5)
        let group = CAAnimation.subrangeGroup([keyframes], startOffset: .nan, duration: 0.4)
        let keyframeDurationClamped = keyframes.duration == 0
        let groupBeginClamped = group.beginTime == 0
        let groupDurationPreserved = group.duration == 0.4
        #expect(keyframeDurationClamped)
        #expect(groupBeginClamped)
        #expect(groupDurationPreserved)

        let builtInTransition = OpacityTransition().respectingPolicy(.reduced, fallback: .fade)
        let preservesPolicy = builtInTransition.policy == .reduced && builtInTransition.fallback == .fade
        #expect(preservesPolicy)
    }
}
