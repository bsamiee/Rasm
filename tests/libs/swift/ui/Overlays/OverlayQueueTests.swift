internal import Foundation
internal import OrderedCollections
internal import SwiftUI
internal import Testing

@testable import Overlays

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor @Test
func oneByOneWaitFinishHoldsNextUntilRemovalCompletes() throws {
    let controller = OverlayController(defaultQueue: .oneByOneWaitFinish, panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let first = controller.present(OverlayDescriptor(lane: .sheet, queue: .oneByOneWaitFinish)) { Text("First") }
    let firstEntry = try #require(controller.entry(for: first.id))
    controller.install(firstEntry, mountID: mountID)
    controller.didPresent(firstEntry, mountID: mountID)

    let second = controller.present(OverlayDescriptor(lane: .sheet, queue: .oneByOneWaitFinish)) { Text("Second") }
    let secondInitiallyQueued = second.state == .queued
    #expect(secondInitiallyQueued)

    first.dismiss()
    let firstDismissing = first.state == .dismissing(.dismissed)
    let secondStillQueued = second.state == .queued
    #expect(firstDismissing)
    #expect(secondStillQueued)

    controller.didRemove(firstEntry, mountID: mountID)
    let firstFinished = first.state == .finished(.dismissed)
    let secondPresenting = second.state == .presenting
    #expect(firstFinished)
    #expect(secondPresenting)
}

@MainActor @Test
func requiredReplacementFailsWhenTargetIsAbsent() {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    let missing = OverlayController(panelHost: .headless()).present { Text("Foreign") }
    let rejected = controller.present(OverlayDescriptor(lane: .toast), replacing: missing) { Text("Replaced") }
    let replacementRejected = rejected.state == .finished(.replacementUnavailable)
    #expect(replacementRejected)
}

@MainActor @Test
func multipleQueueLifoPresentsWithinCapacityAndDrainsNewestFirst() {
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
    let fourthPromotedNext = fourth.state == .presenting
    let thirdStillWaiting = third.state == .queued
    #expect(fourthPromotedNext)
    #expect(thirdStillWaiting)
}

@MainActor @Test
func dismissAllScopesToLaneAndInvalidateRejectsFutureSubmissions() {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    let toast = controller.present(OverlayDescriptor(lane: .toast)) { Text("Toast") }
    let sheet = controller.present(OverlayDescriptor(lane: .sheet)) { Text("Sheet") }

    controller.dismissAll(in: .toast)
    let toastDismissed = toast.state == .finished(.dismissed)
    let sheetRemainsLive = sheet.state == .presenting
    #expect(toastDismissed)
    #expect(sheetRemainsLive)

    controller.invalidate()
    let sheetInvalidated = sheet.state == .finished(.invalidated)
    #expect(sheetInvalidated)

    let rejected = controller.present(OverlayDescriptor(lane: .toast)) { Text("AfterInvalidate") }
    let rejectedImmediately = rejected.state == .finished(.invalidated)
    #expect(rejectedImmediately)
}

@Test
func escapeArmingPublishesOnlyTransitionsAcrossTopEntryChangesAndDismissal() {
    let mountID = UUID()
    let firstID = UUID()
    let peerID = UUID()
    let now = OverlayInstant()
    let first = OverlayRequestState(
        id: firstID,
        lane: .popover,
        band: .floating,
        backend: .inWindow,
        placement: .center,
        priority: 0,
        queue: .oneByOne,
        interaction: .modal(),
        requiresTwoStageEscape: true,
        hasCloseVeto: true,
    )
    let peer = OverlayRequestState(
        id: peerID,
        lane: .dialog,
        band: .modal,
        backend: .inWindow,
        placement: .center,
        priority: 0,
        queue: .oneByOne,
        interaction: .modal(),
        requiresTwoStageEscape: true,
    )
    var state = OverlayReducerState()
    let initialEvents: [(OverlayEvent, [OverlayEffect])] = [
        (.attach(mountID: mountID, isActive: true, clickThrough: false, now: now), []),
        (.submit(first, now: now), []),
        (.install(id: firstID, mountID: mountID, now: now), []),
        (.didPresent(id: firstID, mountID: mountID, now: now), []),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.setActive(isActive: true, clickThrough: false, mountID: mountID, now: now), []),
        (.disarmEscape(id: firstID), [.publishEscapeArmed(id: firstID, isArmed: false)]),
        (.disarmEscape(id: firstID), []),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.submit(peer, now: now), []),
        (.install(id: peerID, mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]),
        (.didPresent(id: peerID, mountID: mountID, now: now), []),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: peerID, isArmed: true)]),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: peerID, isArmed: false)]),
    ]
    let lifecycleEvents: [(OverlayEvent, [OverlayEffect])] = [
        (.didRemove(id: peerID, mountID: mountID, now: now), []),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.escapePressed(mountID: mountID, now: now), []),
        (.closeVetoResolved(id: firstID, reason: .escape, decision: .refuse, now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.setActive(isActive: false, clickThrough: false, mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]),
        (.setActive(isActive: true, clickThrough: false, mountID: mountID, now: now), []),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.detach(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]),
        (.attach(mountID: mountID, isActive: true, clickThrough: false, now: now), []),
        (.install(id: firstID, mountID: mountID, now: now), []),
        (.escapePressed(mountID: mountID, now: now), [.publishEscapeArmed(id: firstID, isArmed: true)]),
        (.invalidate(now: now), [.publishEscapeArmed(id: firstID, isArmed: false)]),
    ]
    for (event, expected) in initialEvents + lifecycleEvents {
        let publications = OverlayReducer.reduce(&state, event: event).filter { effect in
            if case .publishEscapeArmed = effect { true } else { false }
        }
        let matches = publications == expected
        #expect(matches, "\(event)")
    }
}

@Test
func invalidatedReducerRejectsLeaseAcquisitionAndRelease() {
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
