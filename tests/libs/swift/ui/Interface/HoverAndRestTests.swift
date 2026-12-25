internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct HoverAndRestTests {
    @Test func restSuppressesJitterWithinThresholdAndReleasesBeyondIt() {
        var rest = RestFilter(threshold: 3)
        #expect(!rest.isSuppressed)
        let initialAccepted = rest.accepts(CGPoint(x: 10, y: 10))
        #expect(initialAccepted)

        rest.suppress(at: CGPoint(x: 10, y: 10))
        #expect(rest.isSuppressed)

        let microMove = rest.evaluating(CGPoint(x: 12, y: 11))
        #expect(!microMove.accepted)
        #expect(microMove.next.isSuppressed)

        let edgeMove = rest.evaluating(CGPoint(x: 13, y: 10))
        #expect(!edgeMove.accepted)
        #expect(edgeMove.next.isSuppressed)

        let escapeMove = rest.evaluating(CGPoint(x: 13.5, y: 10))
        #expect(escapeMove.accepted)
        #expect(!escapeMove.next.isSuppressed)

        let rejectedInside = !rest.accepts(CGPoint(x: 11, y: 10))
        let acceptedOutside = rest.accepts(CGPoint(x: 14, y: 10))
        #expect(rejectedInside)
        #expect(acceptedOutside)
        #expect(!rest.isSuppressed)

        rest.suppress(at: CGPoint(x: CGFloat.nan, y: 0))
        #expect(!rest.isSuppressed)

        rest.suppress(at: CGPoint(x: 1, y: 1))
        rest.reset()
        #expect(!rest.isSuppressed)
    }

    @Test func hoverIntentSchedulesAsymmetricDwellAndCancelsOnReentryOrRevocation() {
        let dwell = HoverDwell.asymmetric
        let entered = HoverIntentState(isAllowed: true).next(on: .pointerChanged(inside: true), dwell: dwell)
        expectNoDifference(entered.engagementChanged, nil)
        expectNoDifference(entered.scheduleDelay, .milliseconds(90))
        expectNoDifference(entered.state.pendingTarget, true)

        let engaged = entered.state.next(on: .dwellCompleted(target: true), dwell: dwell)
        expectNoDifference(engaged.engagementChanged, true)
        expectNoDifference(engaged.scheduleDelay, nil)
        #expect(engaged.state.isEngaged)

        let exited = engaged.state.next(on: .pointerChanged(inside: false), dwell: dwell)
        expectNoDifference(exited.engagementChanged, nil)
        expectNoDifference(exited.scheduleDelay, .milliseconds(220))
        expectNoDifference(exited.state.pendingTarget, false)

        let reentered = exited.state.next(on: .pointerChanged(inside: true), dwell: dwell)
        expectNoDifference(reentered.engagementChanged, nil)
        expectNoDifference(reentered.scheduleDelay, nil)
        #expect(reentered.state.isEngaged)
        expectNoDifference(reentered.state.pendingTarget, nil)

        let lateExit = reentered.state.next(on: .dwellCompleted(target: false), dwell: dwell)
        expectNoDifference(lateExit.state, reentered.state)
        expectNoDifference(lateExit.engagementChanged, nil)

        let revoked = lateExit.state.next(on: .eligibilityChanged(allowed: false), dwell: dwell)
        expectNoDifference(revoked.engagementChanged, false)
        #expect(!revoked.state.isEngaged)
        #expect(!revoked.state.isAllowed)

        let immediate = HoverIntentState(isAllowed: true).next(on: .pointerChanged(inside: true), dwell: .immediate)
        expectNoDifference(immediate.engagementChanged, true)
        expectNoDifference(immediate.scheduleDelay, nil)
    }
}
