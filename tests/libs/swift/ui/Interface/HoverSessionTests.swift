internal import Algorithms
internal import CustomDump
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct HoverSessionTests {
    @Test func oneSweepWaitsForItsFirstTooltipAlone() {
        let (start, grace) = (HeldClock().now, Duration.milliseconds(400))
        let warm = HoverDwell(exitDelay: HoverDwell.tooltip.exitDelay)
        let open = HoverActivation.idle.opened
        let handedOver = open.opened.closed(at: start, grace: grace)
        let gracePeriod = handedOver.closed(at: start, grace: grace)
        let delays = [
            HoverActivation.idle.dwell(.tooltip, at: start), open.dwell(.tooltip, at: start), handedOver.dwell(.tooltip, at: start + grace),
            gracePeriod.dwell(.tooltip, at: start + .milliseconds(399)), gracePeriod.dwell(.tooltip, at: start + grace)
        ]
        expectNoDifference(delays, [.tooltip, warm, warm, warm, .tooltip])
    }

    @MainActor @Test func aHoldFromBeforeAResetCannotCoolItsReplacement() {
        let session = HoverSession(grace: .zero)
        let replacement = withExtendedLifetime(session.hold()) {
            #expect(session.dwell(.tooltip) == HoverDwell(exitDelay: HoverDwell.tooltip.exitDelay))
            session.reset()
            #expect(session.dwell(.tooltip) == .tooltip)
            return session.hold()
        }
        withExtendedLifetime(replacement) { #expect(session.dwell(.tooltip) == HoverDwell(exitDelay: HoverDwell.tooltip.exitDelay)) }
    }

    @Test func cardOpenedByAKeyStaysUntilThePointerHasBeenOverIt() {
        let states = [false, true, false, true].reductions(HoverState.awaited) { hoverState, isInside in hoverState.next(isInside: isInside) }.dropFirst()
        expectNoDifference(Array(states), [.awaited, .inside, .left, .inside])
    }
}
