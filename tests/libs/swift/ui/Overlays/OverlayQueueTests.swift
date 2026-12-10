import Foundation
import SwiftUI
import Testing

@testable import Overlays

// --- [MODELS] --------------------------------------------------------------------------

@MainActor
private final class OverlaySource {
    var isBound = true
    var builds = 0
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor @Test
func withdrawnOverlaySkipsItsBuilderAndAdmitsNextRequest() {
    let controller = OverlayController(defaultQueue: .oneByOne, panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)
    let first = controller.present(OverlayDescriptor(lane: .popover)) { Text("First") }

    let source = OverlaySource()
    let withdrawn = controller.submit(
        OverlayDescriptor<Void>(lane: .popover),
        replacement: nil,
        refreshSource: { _ in source.isBound ? .current(disablesAnimations: false) : .withdrawn },
    ) { _ in
        source.builds += 1
        return Text("Withdrawn")
    }
    let next = controller.present(OverlayDescriptor(lane: .popover)) { Text("Next") }

    let withdrawnQueued = withdrawn.state == .queued
    let nextQueued = next.state == .queued
    #expect(withdrawnQueued)
    #expect(nextQueued)

    source.isBound = false
    first.dismiss()

    let wasWithdrawn = withdrawn.state == .finished(.withdrawn)
    let nextPresenting = next.state == .presenting
    let zeroBuilds = source.builds == 0
    #expect(wasWithdrawn)
    #expect(nextPresenting)
    #expect(zeroBuilds)
}

@MainActor @Test
func withdrawnReplacementKeepsDisplayedOverlay() throws {
    let controller = OverlayController(defaultQueue: .oneByOne, panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)
    let first = controller.present(OverlayDescriptor(lane: .dialog, interaction: .modal())) { Text("First") }
    let firstEntry = try #require(controller.entry(for: first.id))
    controller.install(firstEntry, mountID: mountID)
    controller.didPresent(firstEntry, mountID: mountID)

    let source = OverlaySource()
    let replacement = controller.submit(
        OverlayDescriptor<Void>(lane: .dialog, interaction: .modal()),
        replacement: .preferred(first.id),
        refreshSource: { _ in source.isBound ? .current(disablesAnimations: false) : .withdrawn },
    ) { _ in Text("Replacement") }

    let replacementEntry = try #require(controller.entry(for: replacement.id))
    try #require(controller.prepare(replacementEntry, mountID: mountID))

    source.isBound = false
    controller.install(replacementEntry, mountID: mountID)

    let firstStayedPresented = first.state == .presented
    let replacementWithdrawn = replacement.state == .finished(.withdrawn)
    let ownerKeptFirst = controller.backdropState.owner?.id == first.id
    #expect(firstStayedPresented)
    #expect(replacementWithdrawn)
    #expect(ownerKeptFirst)
}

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
    let fourthAdmittedNext = fourth.state == .presenting
    let thirdStillWaiting = third.state == .queued
    #expect(fourthAdmittedNext)
    #expect(thirdStillWaiting)
}

@MainActor @Test
func deferredOverlayWaitsUntilSourceDidChangeReevaluates() throws {
    let controller = OverlayController(defaultQueue: .oneByOne, panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let source = OverlaySource()
    source.isBound = false
    let deferred = controller.submit(
        OverlayDescriptor<Void>(lane: .popover),
        replacement: nil,
        refreshSource: { _ in source.isBound ? .current(disablesAnimations: false) : .deferred },
    ) { _ in
        source.builds += 1
        return Text("Deferred")
    }

    let lookedUpEntry = controller.entry(for: deferred.id)
    let entry = try #require(lookedUpEntry)
    let preparedWhileDeferred = controller.prepare(entry, mountID: mountID)
    let stayedPresentingPendingRefresh = deferred.state == .presenting
    let zeroBuildsBeforeChange = source.builds == 0
    #expect(!preparedWhileDeferred)
    #expect(stayedPresentingPendingRefresh)
    #expect(zeroBuildsBeforeChange)

    source.isBound = true
    controller.sourceDidChange(for: deferred.id)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)

    let presentedAfterChange = deferred.state == .presented
    #expect(presentedAfterChange)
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
