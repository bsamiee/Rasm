internal import Algorithms
internal import CustomDump
internal import Testing

@testable import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@Test func oneSweepWaitsForItsFirstTooltipAlone() {
    let (start, grace) = (ContinuousClock.now, Duration.milliseconds(400))
    let warm = HoverDwell(exitDelay: HoverDwell.tooltip.exitDelay)
    let open = HoverWarmth.cold.opened
    let handedOver = open.opened.closed(at: start, grace: grace)
    let cooling = handedOver.closed(at: start, grace: grace)
    let delays = [
        HoverWarmth.cold.dwell(.tooltip, at: start), open.dwell(.tooltip, at: start), handedOver.dwell(.tooltip, at: start + grace), cooling.dwell(.tooltip, at: start + .milliseconds(399)),
        cooling.dwell(.tooltip, at: start + grace)
    ]
    expectNoDifference(delays, [.tooltip, warm, warm, warm, .tooltip])
}

@Test func cardOpenedByAKeyStaysUntilThePointerHasBeenOverIt() {
    let presences = [false, true, false, true].reductions(HoverPresence.awaited) { presence, isInside in presence.next(isInside: isInside) }.dropFirst()
    expectNoDifference(Array(presences), [.awaited, .inside, .left, .inside])
}
