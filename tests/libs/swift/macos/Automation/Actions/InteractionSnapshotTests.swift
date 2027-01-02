internal import AsyncAlgorithms
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import IdentifiedCollections
internal import MacOSSPI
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
private let replacement = WindowRecord(id: document.id, ownerPID: bystander, bounds: document.bounds)
private let resting = [document, palette, inspector, canvas, backdrop]
private let risen = [canvas, document, palette, inspector, backdrop]

private let covers: [(before: InteractionSnapshot, after: InteractionSnapshot, covered: Set<CGWindowID>, raises: [CGWindowID])] = [
    (snapshot(resting), snapshot(resting), [], []), (snapshot(resting), snapshot(risen), [1, 3], [3, 2, 1]),
    (snapshot(resting), snapshot([document, palette, canvas, inspector, backdrop]), [3], [3, 2, 1]), (snapshot(resting), snapshot([canvas, replacement, palette, inspector, backdrop]), [3], [3, 2]),
    (snapshot(resting), snapshot([panel, document, palette, inspector, canvas, backdrop]), [1, 2], [2, 1]),
    (snapshot(resting), snapshot([document, palette, inspector, panel, canvas, backdrop]), [], []), (snapshot(resting), snapshot(risen, front: bystander), [1, 3], []),
    (snapshot([document, palette, inspector, backdrop]), snapshot([panel, document, palette, inspector, backdrop]), [1, 2, 5], [5, 3, 2, 1])
]

private let breaks:
    [(
        before: InteractionSnapshot, after: InteractionSnapshot, posted: CGWindowID?, permitted: Set<ActionStep.StepOutcome.Disturbance.Invariant>,
        broken: Set<ActionStep.StepOutcome.Disturbance.Invariant>
    )] = [
        (snapshot(resting), snapshot(resting), 4, [], []), (snapshot(resting), snapshot(resting, pointer: .zero), 4, [], [.pointer]),
        (snapshot(resting), snapshot(resting, pointer: .zero), 4, [.pointer], []), (snapshot(resting), snapshot(resting, pointer: CGPoint(x: 640, y: 480), motion: 9), 4, [], []),
        (snapshot(resting), snapshot(resting, front: target), 4, [], [.front]), (snapshot(resting), snapshot(resting, keyFocus: target), 4, [], [.keyFocus]),
        (snapshot(resting), snapshot(resting, keyFocus: target), nil, .opening, []), (snapshot(resting), snapshot(risen), 4, [], [.windowOrder]),
        (snapshot(resting), snapshot([document, palette, inspector, dragged, backdrop]), 4, [], [.windowFrame]),
        (snapshot(resting), snapshot([document, palette, inspector, dragged, backdrop]), nil, [], []), (snapshot(resting), snapshot([document, palette, inspector, resized, backdrop]), 4, [], []),
        (snapshot(resting), snapshot(risen, front: target, keyFocus: target, pointer: .zero), 4, [], [.pointer, .front, .keyFocus, .windowOrder]),
        (snapshot(resting), snapshot(risen, front: target, keyFocus: target, pointer: .zero), 4, .foreground, [.pointer]),
        (snapshot(resting, front: target, keyFocus: target), snapshot(risen, front: target, keyFocus: target), 4, [], [])
    ]

private let settlings: [(reads: [(read: Result<InteractionSnapshot, AutomationError>, last: Bool)], repaired: Bool)] = [
    ([(.success(snapshot(risen)), false), (.success(snapshot(resting)), false), (.success(snapshot(risen)), true)], true),
    ([(.success(snapshot(risen)), false), (.success(snapshot(risen)), true)], false)
]

private func snapshot(_ stack: [WindowRecord], front: pid_t = owner, keyFocus: pid_t = owner, pointer: CGPoint? = CGPoint(x: 500, y: 400), motion: UInt32 = 7) -> InteractionSnapshot {
    InteractionSnapshot(pointer: .init(locating: { pointer }, counting: { motion }), front: front, keyFocus: keyFocus, listing: IdentifiedArray(uniqueElements: stack), stacked: stack.map(\.id))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct InteractionSnapshotTests {
    @Test func aReadingKeepsItsWindowsFrontToBackAndTellsTheSurfacesOfAProcessFromItsDocuments() {
        let floor = CGRect(x: 0, y: 0, width: 200, height: 100)
        let menu = WindowRecord(id: 11, ownerPID: target, bounds: floor, level: CGWindowLevelForKey(.popUpMenuWindow), isOrderedIn: true)
        let closing = WindowRecord(id: 12, ownerPID: target, bounds: floor, level: CGWindowLevelForKey(.popUpMenuWindow))
        let inspector = WindowRecord(id: 13, ownerPID: target, bounds: floor, isOrderedIn: true, tags: .hideOnDeactivate)
        let other = WindowRecord(id: 14, ownerPID: bystander, bounds: floor, level: CGWindowLevelForKey(.popUpMenuWindow), isOrderedIn: true)
        let elsewhere = WindowRecord(id: 15, ownerPID: target, bounds: floor)
        let front = WindowRecord(id: 16, ownerPID: target, bounds: floor, isOrderedIn: true)
        let reading = InteractionSnapshot(
            pointer: nil, front: nil, keyFocus: nil, listing: IdentifiedArray(uniqueElements: [elsewhere, front, other, inspector, closing, menu]),
            stacked: [menu.id, other.id, inspector.id, front.id, 99])
        expectNoDifference(reading.windows.map(\.id), [11, 14, 13, 16, 15, 12])
        expectNoDifference(reading.stack.map(\.id), [13, 16])
        expectNoDifference(reading.windows.popUps(of: target), [11])
        expectNoDifference(reading.windows.transients(of: target), [11, 13])
    }

    @Test(arguments: covers) func restoresTheOriginalOrderFromTheLowestCoveredWindowUp(before: InteractionSnapshot, after: InteractionSnapshot, covered: Set<CGWindowID>, raises: [CGWindowID]) {
        expectNoDifference(Set(before.covered(in: after, by: target)), covered)
        expectNoDifference(before.raises(in: after, by: target), raises)
    }

    @Test(arguments: breaks) func namesEachInvariantAStepBrokeWithoutConsent(
        before: InteractionSnapshot, after: InteractionSnapshot, posted: CGWindowID?, permitted: Set<ActionStep.StepOutcome.Disturbance.Invariant>,
        broken: Set<ActionStep.StepOutcome.Disturbance.Invariant>
    ) { expectNoDifference(Set(before.broken(in: after, by: target, posting: posted, permitting: permitted)), broken) }

    @Test(arguments: [false, true]) func omitsPointerDisturbanceWhenHardwareMovesDuringEitherSample(_ firstSample: Bool) {
        let original = CGPoint(x: 500, y: 400)
        let initial: UInt32 = 7
        var motion = initial
        let sampled = InteractionSnapshot.Pointer(
            locating: {
                motion += 1
                return firstSample ? original : .zero
            }, counting: { motion })
        let during = InteractionSnapshot(pointer: sampled, front: owner, keyFocus: owner, listing: IdentifiedArray(uniqueElements: resting), stacked: resting.map(\.id))
        let before = firstSample ? during : snapshot(resting, pointer: original, motion: initial)
        let after = firstSample ? snapshot(resting, pointer: .zero, motion: motion) : during
        #expect(before.broken(in: after, by: target, posting: nil, permitting: []).isEmpty)
    }

    @Test(arguments: [(snapshot(resting), true), (snapshot(resting, pointer: nil), false), (snapshot(resting, pointer: .zero, motion: 8), false)])
    func reportsPointerRepairedOnlyWhenItObservesTheOriginalPosition(settled: InteractionSnapshot, repaired: Bool) async {
        let reads = [(read: Result<InteractionSnapshot, AutomationError>.success(settled), last: true)]
        let reported = await snapshot(resting).disturbances([.pointer], rekeyed: false, settling: reads.async, by: target, posting: nil, permitting: [])
        expectNoDifference(reported.disturbances, [ActionStep.StepOutcome.Disturbance(invariant: .pointer, repaired: repaired)])
        expectNoDifference(reported.failure, nil)
    }

    @Test(arguments: settlings) func reportsTheWindowOrderRepairedOnTheFirstReadThatShowsItRestored(reads: [(read: Result<InteractionSnapshot, AutomationError>, last: Bool)], repaired: Bool) async {
        let reported = await snapshot(resting).disturbances([.windowOrder], rekeyed: false, settling: reads.async, by: target, posting: 4, permitting: [])
        expectNoDifference(reported.disturbances, [ActionStep.StepOutcome.Disturbance(invariant: .windowOrder, repaired: repaired)])
        expectNoDifference(reported.failure, nil)
    }
}
