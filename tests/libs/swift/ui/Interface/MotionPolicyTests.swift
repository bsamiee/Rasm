internal import CustomDump
internal import Foundation
internal import QuartzCore
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let crossfade = Animation.timingCurve(.easeOut, duration: 0.25)
private let motion = Motion(reducedDuration: 0.25)

// --- [TESTS] ---------------------------------------------------------------------------

struct MotionPolicyTests {

    // --- [POLICY]

    @Test(arguments: [(Motion.Policy.system, Motion.Fallback.cut, Animation.bouncy as Animation?), (.reduced, .fade, crossfade), (.reduced, .cut, nil), (.disabled, .fade, nil)])
    func policyDecidesWhatRunsInPlaceOfAnAnimation(policy: Motion.Policy, fallback: Motion.Fallback, expected: Animation?) {
        expectNoDifference(motion.animation(.custom(.bouncy), policy: policy, fallback: fallback), expected)
    }

    @Test func aReducedCutPreventsNestedAnimation() {
        var transaction = Transaction(animation: .smooth)
        motion.apply(to: &transaction, policy: .reduced, fallback: .cut)
        motion.apply(.bouncy, to: &transaction, policy: .system)
        expectNoDifference(transaction.animation, nil)
        #expect(transaction.disablesAnimations)
    }

    @Test(arguments: Motion.Policy.allCases) func respectsLockedTransactions(policy: Motion.Policy) {
        var locked = Transaction(animation: .smooth)
        locked.disablesAnimations = true
        locked.tracksVelocity = true
        motion.apply(.bouncy, to: &locked, policy: policy)
        #expect(locked.disablesAnimations)
        expectNoDifference(locked.animation, .smooth)
        #expect(locked.tracksVelocity)
    }

    @Test(arguments: [(Animation.bouncy as Animation?, crossfade as Animation?), (nil, nil)]) func reductionReplacesOnlyExistingAnimations(running: Animation?, expected: Animation?) {
        var transaction = Transaction(animation: running)
        transaction.tracksVelocity = true
        motion.apply(to: &transaction, policy: .reduced)
        expectNoDifference(transaction.animation, expected)
        #expect(transaction.tracksVelocity)
        #expect(!transaction.disablesAnimations)
    }

    @Test func relativeVelocityFollowsTravelDirectionAndRejectsInvalidMotion() {
        expectNoDifference(Motion.relativeVelocity(gestureVelocity: 200, from: 120, to: 20), -2)
        expectNoDifference(Motion.relativeVelocity(gestureVelocity: 200, from: 50, to: 50), 0)
        expectNoDifference(Motion.relativeVelocity(gestureVelocity: .nan, from: 0, to: 100), 0)
    }

    // --- [ACTIVITY]

    @Test(arguments: [
        (RenderActivity.active, RenderActivity.throttled(hz: 0), RenderActivity.throttled(hz: 1)), (.throttled(hz: 60), .throttled(hz: 30), .throttled(hz: 30)), (.throttled(hz: 30), .paused, .paused)
    ]) func stricterActivityWinsInEitherOrder(first: RenderActivity, second: RenderActivity, expected: RenderActivity) {
        expectNoDifference(first.merged(with: second), expected)
        expectNoDifference(second.merged(with: first), expected)
    }

    @Test(
        arguments: [
            (.nominal, false, false, .active), (.nominal, true, false, .throttled(hz: 60)), (.nominal, false, true, .throttled(hz: 60)), (.serious, false, false, .throttled(hz: 30)),
            (.critical, true, true, .throttled(hz: 15))
        ] as [(ProcessInfo.ThermalState, Bool, Bool, RenderActivity)]) @MainActor func animationsSlowDownWithTheMachine(
            heat: ProcessInfo.ThermalState, savesPower: Bool, prefersReducedUsage: Bool, activity: RenderActivity
        )
    {
        let monitor = PowerMonitor(thermalState: heat, isLowPowerModeEnabled: savesPower)
        expectNoDifference(RenderActivity.Policy().activity(under: monitor.load(prefersReducedUsage: prefersReducedUsage)), activity)
    }

    @MainActor @Test func powerMonitorRereadsAfterRegistrationAndOnNotification() {
        var state: (ProcessInfo.ThermalState, Bool) = (.nominal, false)
        var notify: (@MainActor () -> Void)?
        var reads = 0
        let monitor = PowerMonitor(
            reading: {
                reads += 1
                return state
            },
            observing: { refresh in
                notify = refresh
                state = (.fair, true)
                return []
            })
        expectNoDifference(reads, 2)
        expectNoDifference(monitor.thermalState, .fair)
        #expect(monitor.isLowPowerModeEnabled)
        state = (.critical, false)
        notify?()
        expectNoDifference(monitor.thermalState, .critical)
        #expect(!monitor.isLowPowerModeEnabled)
    }

    // --- [INTERACTION]

    @Test(arguments: [(CGPoint(x: 1.5, y: -0.2), CGPoint(x: 1, y: 0)), (CGPoint(x: 0.25, y: 1), CGPoint(x: 0.25, y: 1)), (CGPoint(x: CGFloat.nan, y: .infinity), CGPoint(x: 0.5, y: 0.5))])
    func aPointerOutsideItsSurfaceIsHeldAtTheEdge(measured: CGPoint, stored: CGPoint) {
        expectNoDifference(SurfaceInteraction(phase: .hovered, normalizedLocation: measured).normalizedLocation, stored)
    }

    @MainActor @Test func theStrongestInteractionWinsAndReleaseKeepsItsPlace() {
        let channel = SurfaceInteractionChannel()
        let (hover, drag) = (UUID(), UUID())
        channel.update(SurfaceInteraction(phase: .dragging, normalizedLocation: CGPoint(x: 0.9, y: 0.1)), from: drag)
        channel.update(SurfaceInteraction(phase: .hovered, normalizedLocation: CGPoint(x: 0.2, y: 0.2)), from: hover)
        expectNoDifference(channel.current.phase, .dragging)
        channel.update(nil, from: drag)
        expectNoDifference(channel.current.phase, .hovered)
        channel.update(nil, from: hover)
        expectNoDifference(channel.current, SurfaceInteraction(normalizedLocation: CGPoint(x: 0.2, y: 0.2)))
        expectNoDifference(channel.current.location(resting: .topLeading), .topLeading)
    }

    @Test(arguments: [(.zero, 1, 1, -1), (CGPoint(x: 1, y: 0.5), 1, 0, 1), (CGPoint(x: 0.75, y: 0.5), 0.5, 0, 0.5)] as [(CGPoint, Double, CGFloat, CGFloat)])
    func aSurfaceLeansTowardThePointerAndNeverPastItsAngle(location: CGPoint, share: Double, x: CGFloat, y: CGFloat) {
        let lean = SurfaceInteraction(phase: .hovered, normalizedLocation: location).lean()
        expectNoDifference(lean.share, share)
        expectNoDifference([lean.axis.x, lean.axis.y], [x, y])
    }

    @Test func aFollowedPointerCountsFromTheLeadingEdge() {
        let measured = SurfaceInteraction(phase: .hovered, normalizedLocation: CGPoint(x: 0.25, y: 0.75), velocity: CGVector(dx: 8, dy: 2))
        expectNoDifference(measured.read(in: .leftToRight), measured)
        expectNoDifference(measured.read(in: .rightToLeft), SurfaceInteraction(phase: .hovered, normalizedLocation: CGPoint(x: 0.75, y: 0.75), velocity: CGVector(dx: -8, dy: 2)))
    }

    // --- [KEYFRAMES]

    @Test(arguments: [0, 0.2]) func aSecondTriggerGoesOnFromTheValueOnScreen(delay: TimeInterval) {
        let pulse = KeyframeTimeline(initialValue: CGFloat(1.04)) { pulseTrack(1.06, from: 1.04, duration: 0.28, delay: delay) }
        let swing = KeyframeTimeline(initialValue: CGFloat(0.7)) { swingTrack(from: 0.7, cycles: 3, duration: 0.32, delay: delay) }
        #expect(abs(pulse.value(time: 0.0001) - 1.04) < 0.001)
        #expect(abs(swing.value(time: 0.0001) - 0.7) < 0.01)
    }

    @Test(arguments: [-2, 0, 3]) func aSwingRestsAtTheEndOfItsTime(cycles: Int) {
        let swing = KeyframeTimeline(initialValue: CGFloat.zero) { swingTrack(from: 0, cycles: cycles, duration: 0.32, delay: 0.1) }
        #expect(abs(swing.duration - 0.42) < 1e-9)
        #expect(abs(swing.value(time: 0.42)) < 1e-9)
    }

    @Test(arguments: [0, 0.2, 1.0 / 3, 1, 1.5]) func aJumpPeaksAtItsStatedHeight(dampingRatio: Double) {
        let spring = Spring(mass: 1, stiffness: 100, damping: 20 * dampingRatio, allowOverDamping: true)
        let launch = spring.launchVelocity(reaching: 40)
        let altitudes = (0...1_000).map { step in spring.value(target: 0.0, initialVelocity: launch, time: Double(step) / 1_000) }
        #expect(abs((altitudes.max() ?? 0) - 40) < 0.01)
    }

    @Test(arguments: [0.0, 30, 40, 55]) func aSecondJumpInTheAirAddsOnlyTheHeightThatIsLeft(altitude: Double) {
        let spring = Spring(mass: 1, stiffness: 100, damping: 6.7)
        let launch = spring.launchVelocity(from: altitude, reaching: 40)
        let altitudes = (0...1_000).map { step in altitude + spring.value(target: -altitude, initialVelocity: launch, time: Double(step) / 1_000) }
        #expect((max(40, altitude) - 0.01...max(46, altitude)).contains(altitudes.max() ?? 0))
    }

    @Test(arguments: [(-10, 0.2, 1), (0, 0.2, 1), (1e6, 0.2, 0.8), (1e6, 0, 1)] as [(CGFloat, CGFloat, CGFloat)]) func aLandingPressesAViewNoFurtherThanItsLimit(
        depth: CGFloat, limit: CGFloat, length: CGFloat
    ) { #expect(abs(pressedLength(under: depth, of: 60, limit: limit) - length) < 1e-3) }

    @Test func aPushFadesOverTheSameTimeAsTheRestOfAnInteraction() {
        var released = SurfaceInteraction(phase: .dragging, velocity: CGVector(dx: 40, dy: -20))
        released.animatableData.scale(by: 0.5)
        expectNoDifference(released.velocity, CGVector(dx: 20, dy: -10))
    }

    @MainActor @Test(arguments: [(0, 0), (0.25, 0.5), (1, 2), (1.5, 2), (-1, 0), (Double.nan, 0)]) func scrubbingStopsAtBothEndsOfALayer(progress: Double, time: CFTimeInterval) {
        let layer = CALayer()
        layer.scrub(progress: progress, duration: 2)
        expectNoDifference(layer.speed, 0)
        expectNoDifference(layer.timeOffset, time)
    }
}
