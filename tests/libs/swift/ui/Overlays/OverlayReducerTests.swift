import Clocks
import Foundation
import Motion
import Observation
import SwiftUI
import Testing
import TestSupport

@testable import Overlays

// --- [OPERATIONS] ----------------------------------------------------------------------

@Test
func overlayBandOrdersToastsAboveModals() {
    let bands = OverlayBand.allCases
    #expect(bands == bands.sorted())
    #expect(OverlayBand.toast > .modal)
    #expect(OverlayBand.modal > .backdrop)
    #expect(OverlayBand.backdrop > .floating)
    #expect(OverlayBand.tooltip > .hud)
    #expect(OverlayBand.notch > .tooltip)
}

@Test
func allElevenLanesProvideConsistentSemanticDefaults() {
    #expect(OverlayLane.allCases.count == 11)
    #expect(OverlayLane.toast.defaultBand > OverlayLane.sheet.defaultBand)
    #expect(OverlayLane.banner.defaultBand > OverlayLane.dialog.defaultBand)
    #expect(OverlayLane.tooltip.defaultBackend == .panel(.tooltip))
    #expect(OverlayLane.hud.defaultBackend == .panel(.hud))
    #expect(OverlayLane.floatingPanel.defaultBackend == .panel(.launcher))
    #expect(OverlayLane.dialog.defaultQueue == .oneByOneWaitFinish)
    #expect(OverlayLane.hud.defaultQueue == .priorityClaims(capacity: 1))
}

@MainActor @Test
func twoStageEscapeArmsFirstThenEvaluatesCloseVeto() async {
    let clock = makeTestClock()
    let controller = OverlayController(clock: OverlayClock(clock))
    let mountID = UUID()
    controller.attach(mountID, active: true)

    var vetoReasons: [OverlayCloseReason] = []
    var decision = OverlayCloseDecision.refuse

    let descriptor = OverlayDescriptor<Void>(
        lane: .dialog,
        interaction: .modal(),
        requiresTwoStageEscape: true,
        closeVeto: { reason in
            vetoReasons.append(reason)
            return decision
        },
    )
    let handle = controller.present(descriptor) { Text("Vetoed") }
    guard let entry = controller.entry(for: handle.id) else {
        Issue.record("Missing active entry")
        return
    }
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)

    controller.handleEscape(mountID: mountID)
    #expect(handle.state == .presented)
    #expect(controller.context(for: handle.id)?.isEscapeArmed == true)
    #expect(vetoReasons.isEmpty)

    controller.handleEscape(mountID: mountID)
    #expect(handle.state == .awaitingCloseVeto(.escape))
    await clock.advance(by: .zero)
    #expect(vetoReasons == [.escape])
    #expect(handle.state == .presented)
    #expect(controller.context(for: handle.id)?.isEscapeArmed == false)

    decision = .allow
    controller.handleEscape(mountID: mountID)
    #expect(handle.state == .presented)
    controller.handleEscape(mountID: mountID)
    await clock.advance(by: .zero)

    #expect(vetoReasons == [.escape, .escape])
    #expect(handle.state == .dismissing(.dismissed))
}

@MainActor @Test
func surfaceLeaseBlocksLowerPriorityAndAdmitsOnRelease() async {
    let controller = OverlayController()
    controller.attach(UUID(), active: true)

    var lease: SurfaceLease? = controller.acquireSurfaceLease(lane: .hud, priority: 10)
    let low = controller.present(OverlayDescriptor(lane: .hud, priority: 5, interaction: .passive)) { Text("Low") }
    let high = controller.present(OverlayDescriptor(lane: .hud, priority: 10, interaction: .passive)) { Text("High") }

    #expect(low.state == .queued)
    #expect(high.state == .presented)

    high.dismiss()
    #expect(low.state == .queued)

    lease.take()?.release()
    #expect(low.state == .presented)

    let blocked: OverlayHandle<Void>
    do {
        let ephemeral = controller.acquireSurfaceLease(lane: .notch, priority: 9)
        blocked = controller.present(OverlayDescriptor(lane: .notch, priority: 5, interaction: .passive)) { Text("Blocked") }
        #expect(blocked.state == .queued)
        _ = ephemeral
    }
    await Task.yield()
    #expect(blocked.state == .presented)
}

@MainActor @Test
func priorityClaimsPreemptsLowerPriorityActiveEntry() {
    let controller = OverlayController()
    controller.attach(UUID(), active: true)

    let low = controller.present(
        OverlayDescriptor(lane: .toast, priority: 1, queue: .priorityClaims(capacity: 1))
    ) { Text("Low") }
    #expect(low.state == .presenting)

    let high = controller.present(
        OverlayDescriptor(lane: .toast, priority: 10, queue: .priorityClaims(capacity: 1))
    ) { Text("High") }
    #expect(low.state == .finished(.replaced))
    #expect(high.state == .presenting)
}

@MainActor @Test
func delayAndDebounceRespectTestClockAndSuspendTimeoutOnHoverAndSleep() async {
    let clock = makeTestClock()
    let controller = OverlayController(clock: OverlayClock(clock))
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let firstDebounced = controller.present(
        OverlayDescriptor(lane: .toast, debounce: .milliseconds(200), debounceKey: "search", timeout: .seconds(1))
    ) { Text("First") }
    await clock.advance(by: .milliseconds(100))
    #expect(firstDebounced.state == .queued)

    let secondDebounced = controller.present(
        OverlayDescriptor(lane: .toast, debounce: .milliseconds(200), debounceKey: "search", timeout: .seconds(1))
    ) { Text("Second") }
    #expect(firstDebounced.state == .finished(.replaced))
    #expect(secondDebounced.state == .queued)

    await clock.advance(by: .milliseconds(150))
    #expect(secondDebounced.state == .queued)

    await clock.advance(by: .milliseconds(50))
    #expect(secondDebounced.state == .presenting)

    guard let entry = controller.entry(for: secondDebounced.id) else {
        Issue.record("Missing debounced entry")
        return
    }
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)
    #expect(secondDebounced.state == .presented)

    await clock.advance(by: .milliseconds(400))
    controller.hover(true, over: entry, mountID: mountID)
    await clock.advance(by: .seconds(5))
    #expect(secondDebounced.state == .presented)

    controller.hover(false, over: entry, mountID: mountID)
    controller.setRenderActivity(.paused)
    await clock.advance(by: .seconds(5))
    #expect(secondDebounced.state == .presented)

    controller.setRenderActivity(.active)
    await clock.advance(by: .milliseconds(599))
    #expect(secondDebounced.state == .presented)

    await clock.advance(by: .milliseconds(1))
    #expect(secondDebounced.state == .dismissing(.timedOut))
    controller.didRemove(entry, mountID: mountID)
    #expect(secondDebounced.state == .finished(.timedOut))
}

@MainActor @Test
func perLaneObservationIsolatesUnrelatedLanes() {
    let controller = OverlayController()
    controller.attach(UUID(), active: true)

    var toastDidChange = false
    withObservationTracking {
        _ = controller.slots(in: .toast)
    } onChange: {
        toastDidChange = true
    }

    _ = controller.present(OverlayDescriptor(lane: .hud, interaction: .passive)) { Text("HUD") }
    #expect(!toastDidChange)

    _ = controller.present(OverlayDescriptor(lane: .toast)) { Text("Toast") }
    #expect(toastDidChange)
}

@MainActor @Test
func presentResultCompletesWithTypedOutputAndPublishesSnapshot() async throws {
    let clock = makeTestClock()
    let controller = OverlayController(clock: OverlayClock(clock))
    controller.attach(UUID(), active: true)

    let handle = controller.presentResult(OverlayDescriptor<Int>(lane: .dialog)) { _ in
        Text("Pick")
    }
    let snapshot = controller.snapshot()
    #expect(snapshot.lanes[.dialog]?.active.first?.id == handle.id)

    handle.complete(42)
    let outcome = try await handle.waitUntilFinished()
    #expect(outcome == .completed(42))
}
