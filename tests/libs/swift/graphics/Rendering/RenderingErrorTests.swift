internal import CustomDump
internal import Foundation
internal import SchedulingLayout
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func planned(least: Double, most: Double) -> RenderingError.Refusal? {
    let control: StaticString = "shapes.stroke"
    return unsafe RenderingError(scheduling_refusal(control: UnsafeRawPointer(control.utf8Start).assumingMemoryBound(to: CChar.self), value: 2, least: least, most: most, row: 2, reserved: 0)).refusal
}

private func reported(_ limits: [String: Double]) -> RenderingError.Refusal? {
    let stated: [String: Any] = [SCHEDULING_ERROR_CONTROL_KEY: "shapes.stroke", SCHEDULING_ERROR_ROW_KEY: 1, SCHEDULING_ERROR_VALUE_KEY: 2.0]
    return RenderingError.operationFailed(.invalid, NSError(domain: "scheduling", code: 1, userInfo: stated.merging(limits) { _, limit in limit })).refusal
}

// --- [TESTS] ---------------------------------------------------------------------------

struct RenderingErrorTests {
    @Test(
        arguments: [(0, 1, .outside(0...1)), (0, 0, .outside(0...0)), (0, -1, .invalid), (1, 0, .invalid), (.nan, 1, .invalid), (0, .nan, .invalid)]
            as [(Double, Double, RenderingError.Refusal.Reason)]) func aRefusalOfANativeRowIsReadAlikeFromAPlanAndFromAnError(least: Double, most: Double, reason: RenderingError.Refusal.Reason) throws
    {
        let refusals = [planned(least: least, most: most), reported([SCHEDULING_ERROR_LEAST_KEY: least, SCHEDULING_ERROR_MOST_KEY: most])]
        try refusals.forEach { refusal in
            let refusal = try #require(refusal)
            #expect(refusal.reason == reason)
            #expect(refusal.place == "shapes.stroke[1]")
            #expect(refusal.row == 1)
            #expect(refusal.value == 2)
        }
    }

    @Test(
        arguments: [([SCHEDULING_ERROR_LEAST_KEY: 3], .outside(3 ... .infinity)), ([SCHEDULING_ERROR_MOST_KEY: 1], .outside(-.infinity...1)), ([:], .invalid)]
            as [([String: Double], RenderingError.Refusal.Reason)]) func anErrorThatStatesOneLimitLeavesTheOtherOpen(limits: [String: Double], reason: RenderingError.Refusal.Reason)
    { #expect(reported(limits)?.reason == reason) }

    @Test func aPlanThatRefusesWithoutAControlIsUnavailable() { #expect(unsafe RenderingError(scheduling_refusal()) == .unavailable(.plan)) }
}
