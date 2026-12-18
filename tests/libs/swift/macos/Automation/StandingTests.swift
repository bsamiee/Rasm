internal import AsyncAlgorithms
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let owner: pid_t = 10
private let target: pid_t = 20
private let bystander: pid_t = 30
private let document = WindowRecord(id: 1, ownerPID: owner, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
private let palette = WindowRecord(id: 2, ownerPID: owner, bounds: CGRect(x: 900, y: 0, width: 300, height: 300))
private let inspector = WindowRecord(id: 3, ownerPID: bystander, bounds: CGRect(x: 50, y: 50, width: 300, height: 300))
private let canvas = WindowRecord(id: 4, ownerPID: target, bounds: CGRect(x: 100, y: 100, width: 400, height: 300))
private let backdrop = WindowRecord(id: 5, ownerPID: bystander, bounds: CGRect(x: 0, y: 0, width: 2000, height: 1200))
private let panel = WindowRecord(id: 6, ownerPID: target, bounds: CGRect(x: 700, y: 0, width: 300, height: 300))
private let dragged = WindowRecord(id: 4, ownerPID: target, bounds: CGRect(x: 300, y: 220, width: 400, height: 300))
private let resized = WindowRecord(id: 4, ownerPID: target, bounds: CGRect(x: 300, y: 220, width: 640, height: 480))
private let resting = [document, palette, inspector, canvas, backdrop]
private let risen = [canvas, document, palette, inspector, backdrop]
private let covers: [(before: Standing, after: Standing, covered: Set<CGWindowID>, raises: [CGWindowID])] = [
    (standing(resting), standing(resting), [], []), (standing(resting), standing(risen), [1, 3], [1]),
    (standing(resting), standing([document, palette, canvas, inspector, backdrop]), [3], []),
    (standing(resting), standing([panel, document, palette, inspector, canvas, backdrop]), [1, 2], [2, 1]),
    (standing(resting), standing([document, palette, inspector, panel, canvas, backdrop]), [], []), (standing(resting), standing(risen, front: bystander), [1, 3], []),
    (standing([document, palette, inspector, backdrop]), standing([panel, document, palette, inspector, backdrop]), [1, 2, 5], [2, 1])
]
private let breaks: [(before: Standing, after: Standing, aimed: CGWindowID?, consented: Bool, broken: Set<ActionStep.StepOutcome.Disturbance.Invariant>)] = [
    (standing(resting), standing(resting), 4, false, []), (standing(resting), standing(resting, pointer: .zero), 4, false, [.pointer]),
    (standing(resting), standing(resting, pointer: CGPoint(x: 640, y: 480), motion: 9), 4, false, []), (standing(resting), standing(resting, front: target), 4, false, [.front]),
    (standing(resting), standing(resting, keyFocus: target), 4, false, [.keyFocus]), (standing(resting), standing(risen), 4, false, [.windowOrder]),
    (standing(resting), standing([document, palette, inspector, dragged, backdrop]), 4, false, [.windowFrame]),
    (standing(resting), standing([document, palette, inspector, dragged, backdrop]), nil, false, []),
    (standing(resting), standing([document, palette, inspector, resized, backdrop]), 4, false, []),
    (standing(resting), standing(risen, front: target, keyFocus: target, pointer: .zero), 4, false, [.pointer, .front, .keyFocus, .windowOrder]),
    (standing(resting), standing(risen, front: target, keyFocus: target, pointer: .zero), 4, true, [.pointer]),
    (standing(resting, front: target, keyFocus: target), standing(risen, front: target, keyFocus: target), 4, false, [])
]
private let settlings: [(reads: [(read: Result<Standing, AutomationError>, last: Bool)], repaired: Bool)] = [
    ([(.success(standing(risen)), false), (.success(standing(resting)), false), (.success(standing(risen)), true)], true),
    ([(.success(standing(risen)), false), (.success(standing(risen)), true)], false)
]

private func standing(_ stack: [WindowRecord], front: pid_t = owner, keyFocus: pid_t = owner, pointer: CGPoint = CGPoint(x: 500, y: 400), motion: UInt32 = 7) -> Standing {
    Standing(pointer: pointer, motion: motion, front: front, keyFocus: keyFocus, stack: stack)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

struct StandingTests {
    @Test(arguments: covers) func raisesTheFrontApplicationsLeadingWindowsATargetWindowCameToCover(before: Standing, after: Standing, covered: Set<CGWindowID>, raises: [CGWindowID]) {
        expectNoDifference(Set(before.covered(in: after, by: target)), covered)
        expectNoDifference(before.raises(in: after, by: target), raises)
    }

    @Test(arguments: breaks) func namesEachInvariantAStepBrokeWithoutConsent(
        before: Standing, after: Standing, aimed: CGWindowID?, consented: Bool, broken: Set<ActionStep.StepOutcome.Disturbance.Invariant>
    ) {
        expectNoDifference(Set(before.broken(in: after, by: target, aimed: aimed, consented: consented)), broken)
    }

    @Test(arguments: settlings) func reportsTheWindowOrderRepairedOnTheFirstReadThatShowsItRestored(reads: [(read: Result<Standing, AutomationError>, last: Bool)], repaired: Bool) async throws {
        let reported = try await standing(resting).disturbances([.windowOrder], rekeyed: false, settling: reads.async, by: target, aimed: 4, consented: false)
        expectNoDifference(reported, [ActionStep.StepOutcome.Disturbance(invariant: .windowOrder, repaired: repaired)])
    }
}
