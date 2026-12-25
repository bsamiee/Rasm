internal import AsyncAlgorithms
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import IdentifiedCollections
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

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

private func standing(_ stack: [WindowRecord], front: pid_t = owner, keyFocus: pid_t = owner, pointer: CGPoint? = CGPoint(x: 500, y: 400), motion: UInt32 = 7) -> Standing {
    Standing(pointer: .init(locating: { pointer }, counting: { motion }), front: front, keyFocus: keyFocus, stack: stack)
}

private let covers: [(before: Standing, after: Standing, covered: Set<CGWindowID>, raises: [CGWindowID])] = [
    (standing(resting), standing(resting), [], []), (standing(resting), standing(risen), [1, 3], [3, 2, 1]),
    (standing(resting), standing([document, palette, canvas, inspector, backdrop]), [3], [3, 2, 1]),
    (standing(resting), standing([panel, document, palette, inspector, canvas, backdrop]), [1, 2], [2, 1]),
    (standing(resting), standing([document, palette, inspector, panel, canvas, backdrop]), [], []), (standing(resting), standing(risen, front: bystander), [1, 3], []),
    (standing([document, palette, inspector, backdrop]), standing([panel, document, palette, inspector, backdrop]), [1, 2, 5], [5, 3, 2, 1])
]
private let breaks: [(before: Standing, after: Standing, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>, broken: Set<ActionStep.StepOutcome.Disturbance.Invariant>)] = [
    (standing(resting), standing(resting), 4, [], []), (standing(resting), standing(resting, pointer: .zero), 4, [], [.pointer]),
    (standing(resting), standing(resting, pointer: .zero), 4, [.pointer], []), (standing(resting), standing(resting, pointer: CGPoint(x: 640, y: 480), motion: 9), 4, [], []),
    (standing(resting), standing(resting, front: target), 4, [], [.front]), (standing(resting), standing(resting, keyFocus: target), 4, [], [.keyFocus]),
    (standing(resting), standing(resting, keyFocus: target), nil, .opening, []), (standing(resting), standing(risen), 4, [], [.windowOrder]),
    (standing(resting), standing([document, palette, inspector, dragged, backdrop]), 4, [], [.windowFrame]),
    (standing(resting), standing([document, palette, inspector, dragged, backdrop]), nil, [], []), (standing(resting), standing([document, palette, inspector, resized, backdrop]), 4, [], []),
    (standing(resting), standing(risen, front: target, keyFocus: target, pointer: .zero), 4, [], [.pointer, .front, .keyFocus, .windowOrder]),
    (standing(resting), standing(risen, front: target, keyFocus: target, pointer: .zero), 4, .foreground, [.pointer]),
    (standing(resting, front: target, keyFocus: target), standing(risen, front: target, keyFocus: target), 4, [], [])
]
private let settlings: [(reads: [(read: Result<Standing, AutomationError>, last: Bool)], repaired: Bool)] = [
    ([(.success(standing(risen)), false), (.success(standing(resting)), false), (.success(standing(risen)), true)], true),
    ([(.success(standing(risen)), false), (.success(standing(risen)), true)], false)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct StandingTests {
    @Test func aReadingKeepsItsWindowsFrontToBackAndTellsTheSurfacesOfAProcessFromItsDocuments() {
        let floor = CGRect(x: 0, y: 0, width: 200, height: 100)
        let menu = WindowRecord(id: 11, ownerPID: target, bounds: floor, level: CGWindowLevelForKey(.popUpMenuWindow), isOrderedIn: true)
        let closing = WindowRecord(id: 12, ownerPID: target, bounds: floor, level: CGWindowLevelForKey(.popUpMenuWindow))
        let inspector = WindowRecord(id: 13, ownerPID: target, bounds: floor, isOrderedIn: true, tags: .hideOnDeactivate)
        let other = WindowRecord(id: 14, ownerPID: bystander, bounds: floor, level: CGWindowLevelForKey(.popUpMenuWindow), isOrderedIn: true)
        let elsewhere = WindowRecord(id: 15, ownerPID: target, bounds: floor)
        let front = WindowRecord(id: 16, ownerPID: target, bounds: floor, isOrderedIn: true)
        let reading = Standing(
            pointer: nil, front: nil, keyFocus: nil, listing: IdentifiedArray(uniqueElements: [elsewhere, front, other, inspector, closing, menu]),
            stacked: [menu.id, other.id, inspector.id, front.id, 99])
        expectNoDifference(reading.windows.map(\.id), [11, 14, 13, 16, 15, 12])
        expectNoDifference(reading.stack.map(\.id), [13, 16])
        expectNoDifference(reading.windows.popUps(of: target), [11])
        expectNoDifference(reading.windows.transients(of: target), [11, 13])
    }

    @Test(arguments: covers) func raisesBottomFirstEveryWindowThatStoodAboveTheLowestWindowATargetWindowCameToCover(before: Standing, after: Standing, covered: Set<CGWindowID>, raises: [CGWindowID]) {
        expectNoDifference(Set(before.covered(in: after, by: target)), covered)
        expectNoDifference(before.raises(in: after, by: target), raises)
    }

    @Test(arguments: breaks) func namesEachInvariantAStepBrokeWithoutConsent(
        before: Standing, after: Standing, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>, broken: Set<ActionStep.StepOutcome.Disturbance.Invariant>
    ) { expectNoDifference(Set(before.broken(in: after, by: target, aimed: aimed, granted: granted)), broken) }

    @Test(arguments: [false, true]) func omitsPointerDisturbanceWhenHardwareMovesDuringEitherSample(_ firstSample: Bool) {
        let original = CGPoint(x: 500, y: 400)
        let initial: UInt32 = 7
        var motion = initial
        let sampled = Standing.Pointer(
            locating: {
                motion += 1
                return firstSample ? original : .zero
            }, counting: { motion })
        let during = Standing(pointer: sampled, front: owner, keyFocus: owner, stack: resting)
        let before = firstSample ? during : standing(resting, pointer: original, motion: initial)
        let after = firstSample ? standing(resting, pointer: .zero, motion: motion) : during
        #expect(before.broken(in: after, by: target, aimed: nil, granted: []).isEmpty)
    }

    @Test(arguments: [(standing(resting), true), (standing(resting, pointer: nil), false), (standing(resting, pointer: .zero, motion: 8), false)])
    func reportsPointerRepairedOnlyWhenItObservesTheOriginalPosition(settled: Standing, repaired: Bool) async throws {
        let reads = [(read: Result<Standing, AutomationError>.success(settled), last: true)]
        let reported = try await standing(resting).disturbances([.pointer], rekeyed: false, settling: reads.async, by: target, aimed: nil, granted: [])
        expectNoDifference(reported, [ActionStep.StepOutcome.Disturbance(invariant: .pointer, repaired: repaired)])
    }

    @Test(arguments: settlings) func reportsTheWindowOrderRepairedOnTheFirstReadThatShowsItRestored(reads: [(read: Result<Standing, AutomationError>, last: Bool)], repaired: Bool) async throws {
        let reported = try await standing(resting).disturbances([.windowOrder], rekeyed: false, settling: reads.async, by: target, aimed: 4, granted: [])
        expectNoDifference(reported, [ActionStep.StepOutcome.Disturbance(invariant: .windowOrder, repaired: repaired)])
    }
}
