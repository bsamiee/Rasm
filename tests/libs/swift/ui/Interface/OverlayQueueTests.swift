internal import CustomDump
internal import Foundation
internal import OrderedCollections
internal import SwiftUI
internal import Testing

@testable import Interface

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor @Test func oneByOneWaitFinishHoldsNextUntilRemovalCompletes() throws {
    let controller = OverlayController(defaultQueue: .oneByOneWaitFinish, panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let first = controller.present(OverlayDescriptor(lane: .sheet, queue: .oneByOneWaitFinish)) { Text("First") }
    let firstEntry = try #require(controller.entry(for: first.id))
    controller.install(firstEntry, mountID: mountID)
    controller.didPresent(firstEntry, mountID: mountID)

    let second = controller.present(OverlayDescriptor(lane: .sheet, queue: .oneByOneWaitFinish)) { Text("Second") }
    expectNoDifference(second.state, .queued)

    first.dismiss()
    expectNoDifference(first.state, .dismissing(.dismissed))
    expectNoDifference(second.state, .queued)

    controller.didRemove(firstEntry, mountID: mountID)
    let firstFinished = first.state == .finished(.dismissed)
    let secondPresenting = second.state == .presenting
    #expect(firstFinished)
    #expect(secondPresenting)
}

@MainActor @Test func requiredReplacementFailsWhenTargetIsAbsent() {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    let missing = OverlayController(panelHost: .headless()).present { Text("Foreign") }
    let rejected = controller.present(OverlayDescriptor(lane: .toast), replacing: missing) { Text("Replaced") }
    expectNoDifference(rejected.state, .finished(.replacementUnavailable))
}

@MainActor @Test func staleRemovalFromPreviousMountCannotDrainTheRemountedQueue() throws {
    let controller = OverlayController(defaultQueue: .oneByOneWaitFinish, panelHost: .headless())
    let originalMount = UUID()
    let currentMount = UUID()
    controller.attach(originalMount, active: true)
    let descriptor = OverlayDescriptor<Void>(lane: .sheet, backend: .inWindow, queue: .oneByOneWaitFinish)
    let first = controller.present(descriptor) { Text("First") }
    let originalEntry = try #require(controller.entry(for: first.id))
    controller.install(originalEntry, mountID: originalMount)
    controller.didPresent(originalEntry, mountID: originalMount)
    let next = controller.present(descriptor) { Text("Next") }
    #expect(next.state == .queued)

    controller.detach(originalMount)
    controller.attach(currentMount, active: true)
    let remountedEntry = try #require(controller.entry(for: first.id))
    controller.install(remountedEntry, mountID: currentMount)
    controller.didPresent(remountedEntry, mountID: currentMount)
    first.dismiss()
    controller.didRemove(originalEntry, mountID: originalMount)
    #expect(first.state == .dismissing(.dismissed))
    #expect(next.state == .queued)

    controller.didRemove(remountedEntry, mountID: currentMount)
    #expect(first.state == .finished(.dismissed))
    #expect(next.state == .presenting)
}

@MainActor @Test func priorityClaimsPreemptEntireSlotsWhileAReplacementIsInstalling() throws {
    let controller = OverlayController(panelHost: .headless())
    let mount = UUID()
    controller.attach(mount, active: true)
    func toast(_ priority: Int) -> OverlayDescriptor<Void> { OverlayDescriptor(lane: .toast, priority: priority, queue: .priorityClaims(capacity: 1)) }
    let original = controller.present(toast(1)) { Text("Uploading") }
    let entry = try #require(controller.entry(for: original.id))
    controller.install(entry, mountID: mount)
    controller.didPresent(entry, mountID: mount)

    let replacement = controller.present(toast(10), replacing: original) { Text("Upload failed") }
    let waiting = controller.present(toast(5)) { Text("Offline") }
    expectNoDifference(original.state, .presented)
    expectNoDifference(replacement.state, .presenting)
    expectNoDifference(waiting.state, .queued)

    let urgent = controller.present(toast(20)) { Text("Storage full") }
    expectNoDifference(original.state, .dismissing(.replaced))
    expectNoDifference(replacement.state, .finished(.replaced))
    expectNoDifference(waiting.state, .queued)
    expectNoDifference(urgent.state, .presenting)
    controller.didRemove(entry, mountID: mount)
    urgent.dismiss()
    expectNoDifference(waiting.state, .presenting)
}

@MainActor @Test func multipleQueueLifoPresentsWithinCapacityAndDrainsNewestFirst() {
    let controller = OverlayController(panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)
    let queue: OverlayQueue = .multiple(capacity: 2, order: .lifo)

    let first = controller.present(OverlayDescriptor(lane: .floatingPanel, backend: .inWindow, queue: queue)) { Text("1") }
    let second = controller.present(OverlayDescriptor(lane: .floatingPanel, backend: .inWindow, queue: queue)) { Text("2") }
    let third = controller.present(OverlayDescriptor(lane: .floatingPanel, backend: .inWindow, queue: queue)) { Text("3") }
    let fourth = controller.present(OverlayDescriptor(lane: .floatingPanel, backend: .inWindow, queue: queue)) { Text("4") }

    let firstPresenting = first.state == .presenting
    let secondPresenting = second.state == .presenting
    let thirdQueued = third.state == .queued
    let fourthQueued = fourth.state == .queued
    #expect(firstPresenting)
    #expect(secondPresenting)
    #expect(thirdQueued)
    #expect(fourthQueued)

    first.dismiss()
    expectNoDifference(fourth.state, .presenting)
    expectNoDifference(third.state, .queued)
}

@MainActor @Test func dismissAllScopesToLaneAndInvalidateRejectsFutureSubmissions() {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    let toast = controller.present(OverlayDescriptor(lane: .toast)) { Text("Toast") }
    let sheet = controller.present(OverlayDescriptor(lane: .sheet)) { Text("Sheet") }

    controller.dismissAll(in: .toast)
    expectNoDifference(toast.state, .finished(.dismissed))
    expectNoDifference(sheet.state, .presenting)

    controller.invalidate()
    expectNoDifference(sheet.state, .finished(.invalidated))

    let rejected = controller.present(OverlayDescriptor(lane: .toast)) { Text("AfterInvalidate") }
    expectNoDifference(rejected.state, .finished(.invalidated))
}

@Test func escapeArmingPublishesOnlyTransitionsAcrossTopEntryChangesAndDismissal() {
    let mountID = UUID()
    let firstID = UUID()
    let peerID = UUID()
    let now = OverlayInstant()
    let first = OverlayRequestState(
        id: firstID, lane: .popover, band: .floating, backend: .inWindow, placement: .center, priority: 0, queue: .oneByOne, interaction: .modal(), requiresTwoStageEscape: true, hasCloseVeto: true)
    let peer = OverlayRequestState(id: peerID, lane: .dialog, band: .modal, backend: .inWindow, placement: .center, priority: 0, queue: .oneByOne, interaction: .modal(), requiresTwoStageEscape: true)
    var state = OverlayReducerState()
    let initialEvents: [(OverlayEvent, [OverlayEffect])] = [
        (.attach(mountID: mountID, isActive: true, clickThrough: false, now: now), []), (.submit(first, now: now), []), (.install(id: firstID, mountID: mountID, now: now), []),
        (.didPresent(id: firstID, mountID: mountID, now: now), []), (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.setActive(isActive: true, clickThrough: false, mountID: mountID, now: now), []), (.disarmEscape(id: firstID), [.publishEscapeArmed(id: firstID, isArmed: false)]),
        (.disarmEscape(id: firstID), []), (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]), (.submit(peer, now: now), []),
        (.install(id: peerID, mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]), (.didPresent(id: peerID, mountID: mountID, now: now), []),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: peerID, isArmed: true)]), (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: peerID, isArmed: false)])
    ]
    let lifecycleEvents: [(OverlayEvent, [OverlayEffect])] = [
        (.didRemove(id: peerID, mountID: mountID, now: now), []), (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.escapePressed(mountID: mountID, now: now), []), (.closeVetoResolved(id: firstID, reason: .escape, decision: .refuse, now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.setActive(isActive: false, clickThrough: false, mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]),
        (.setActive(isActive: true, clickThrough: false, mountID: mountID, now: now), []), (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.detach(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]), (.attach(mountID: mountID, isActive: true, clickThrough: false, now: now), []),
        (.install(id: firstID, mountID: mountID, now: now), []), (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.invalidate(now: now), [.publishEscapeArmed(id: firstID, isArmed: false)])
    ]
    (initialEvents + lifecycleEvents).forEach { event, expected in
        let publications = OverlayReducer.reduce(&state, event: event).filter { effect in
            switch effect {
            case .publishEscapeArmed: true
            default: false
            }
        }
        let matches = publications == expected
        #expect(matches, "\(event)")
    }
}

@Test func invalidatedReducerRejectsLeaseAcquisitionAndRelease() {
    let now = OverlayInstant()
    let leaseID = UUID()
    var state = OverlayReducerState()
    _ = OverlayReducer.reduce(&state, event: .invalidate(now: now))

    let effects = OverlayReducer.reduce(&state, event: .acquireLease(id: leaseID, lane: .dialog, priority: 1, now: now))
    #expect(effects.isEmpty)
    #expect(state.leases.isEmpty)

    let release = OverlayReducer.reduce(&state, event: .releaseLease(id: leaseID, now: now))
    #expect(release.isEmpty)
}
