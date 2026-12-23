internal import AppKit
internal import AsyncAlgorithms
internal import Clocks
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Observation
internal import SwiftUI
internal import Synchronization
internal import Testing

@testable import Interface

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PRIORITY]

@Test func transientOverlaysRemainAboveBlockingSurfaces() {
    #expect(OverlayLane.toast.defaultBand > OverlayLane.sheet.defaultBand)
    #expect(OverlayLane.banner.defaultBand > OverlayLane.dialog.defaultBand)
    #expect(OverlayBand.modal > .backdrop)
    #expect(OverlayBand.backdrop > .floating)
    #expect(OverlayBand.tooltip > .hud)
    #expect(OverlayBand.notch > .tooltip)
}

@MainActor @Test func surfaceLeaseBlocksLowerPriorityAndPromotesOnRelease() async {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    var lease: SurfaceLease? = controller.acquireSurfaceLease(lane: .hud, priority: 10)
    let low = controller.present(OverlayDescriptor(lane: .hud, priority: 5, interaction: .passive)) { Text("Low") }
    let high = controller.present(OverlayDescriptor(lane: .hud, priority: 10, interaction: .passive)) { Text("High") }

    expectNoDifference(low.state, .queued)
    expectNoDifference(high.state, .presented)

    high.dismiss()
    expectNoDifference(low.state, .queued)

    lease.take()?.release()
    expectNoDifference(low.state, .presented)

    let blocked: OverlayHandle<Void>
    do {
        let ephemeral = controller.acquireSurfaceLease(lane: .notch, priority: 9)
        blocked = controller.present(OverlayDescriptor(lane: .notch, priority: 5, interaction: .passive)) { Text("Blocked") }
        expectNoDifference(blocked.state, .queued)
        _ = ephemeral
    }
    await Task.yield()
    expectNoDifference(blocked.state, .presented)
}

@MainActor @Test func priorityClaimsPreemptsLowerPriorityActiveEntry() {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    let low = controller.present(OverlayDescriptor(lane: .toast, priority: 1, queue: .priorityClaims(capacity: 1))) { Text("Low") }
    expectNoDifference(low.state, .presenting)

    let high = controller.present(OverlayDescriptor(lane: .toast, priority: 10, queue: .priorityClaims(capacity: 1))) { Text("High") }
    expectNoDifference(low.state, .finished(.replaced))
    expectNoDifference(high.state, .presenting)
}

@MainActor @Test func priorityClaimsRespectsRefillDelayBeforePreemption() async {
    let clock = TestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    controller.attach(UUID(), active: true)
    let queue: OverlayQueue = .priorityClaims(capacity: 2)

    let first = controller.present(OverlayDescriptor(lane: .toast, priority: 5, refillDelay: .milliseconds(250), queue: queue)) { Text("First") }
    let second = controller.present(OverlayDescriptor(lane: .toast, priority: 1, queue: queue)) { Text("Second") }
    let waitingLow = controller.present(OverlayDescriptor(lane: .toast, priority: 0, queue: queue)) { Text("Waiting") }
    expectNoDifference(waitingLow.state, .queued)

    first.dismiss()
    let third = controller.present(OverlayDescriptor(lane: .toast, priority: 100, queue: queue)) { Text("Third") }
    expectNoDifference(third.state, .queued)
    expectNoDifference(second.state, .presenting)

    await clock.advance(by: .milliseconds(249))
    expectNoDifference(third.state, .queued)

    await clock.advance(by: .milliseconds(1))
    expectNoDifference(third.state, .presenting)
}

// --- [DISMISSAL]

@Test func overlayGestureEvaluatesDragAndWheelDismissWithAbandonedGestureReset() throws {
    let gestures = (OverlayGesture.dragDismiss(edge: .bottom, threshold: 40), OverlayGesture.dragDismiss(edge: .leading, threshold: 30), OverlayGesture.wheelDismiss(axis: .vertical, threshold: 44))
    let dismissals: (OverlayGesture.DragDismiss, OverlayGesture.DragDismiss, OverlayGesture.WheelDismiss)? =
        switch gestures {
        case (.dragDismiss(let bottom), .dragDismiss(let leading), .wheelDismiss(let vertical)): (bottom, leading, vertical)
        default: nil
        }
    let (bottomDrag, leadingDrag, verticalWheel) = try #require(dismissals, "Expected drag and wheel dismiss gestures")

    #expect(bottomDrag.shouldDismiss(for: CGSize(width: 0, height: 40)))
    #expect(!bottomDrag.shouldDismiss(for: CGSize(width: 0, height: 39)))
    #expect(leadingDrag.shouldDismiss(for: CGSize(width: -35, height: 0)))
    #expect(!leadingDrag.shouldDismiss(for: CGSize(width: 35, height: 0)))

    let firstGesture = try #require(verticalWheel.evaluating(sample: WheelSample(delta: 30, isPrecise: true, phase: .began, timestamp: 1), sequence: .idle, accumulated: 0))
    let endedWithoutMomentum = try #require(
        verticalWheel.evaluating(sample: WheelSample(delta: 0, isPrecise: true, phase: .ended, timestamp: 1.05), sequence: firstGesture.sequence, accumulated: firstGesture.accumulated))
    #expect(!endedWithoutMomentum.shouldDismiss)

    let separateGesture = try #require(
        verticalWheel.evaluating(sample: WheelSample(delta: 25, isPrecise: true, phase: .began, timestamp: 5), sequence: endedWithoutMomentum.sequence, accumulated: endedWithoutMomentum.accumulated))
    expectNoDifference(separateGesture.accumulated, 25)
    #expect(!separateGesture.shouldDismiss)

    let crossingThreshold = try #require(
        verticalWheel.evaluating(sample: WheelSample(delta: 20, isPrecise: true, phase: .changed, timestamp: 5.02), sequence: separateGesture.sequence, accumulated: separateGesture.accumulated))
    #expect(crossingThreshold.shouldDismiss)
    let resetAfterDismiss = crossingThreshold.sequence == .idle && crossingThreshold.accumulated == 0
    #expect(resetAfterDismiss)
}

@MainActor @Test func twoStageEscapeArmsFirstThenEvaluatesCloseVeto() async throws {
    let clock = TestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let vetoState = Mutex<(reasons: [OverlayCloseReason], decision: OverlayCloseDecision)>(([], .refuse))

    let descriptor = OverlayDescriptor<Void>(
        lane: .dialog, interaction: .modal(), requiresTwoStageEscape: true,
        closeVeto: { reason in
            vetoState.withLock { state in
                state.reasons.append(reason)
                return state.decision
            }
        })
    let handle = controller.present(descriptor) { Text("Vetoed") }
    let entry = try #require(controller.entry(for: handle.id), "Missing active entry")
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)

    controller.handleEscape(mountID: mountID)
    let armedFirst = handle.state == .presented
    let escapeIsArmed = controller.entry(for: handle.id)?.context.isEscapeArmed == true
    let reasonsBeforeSecondEscape = vetoState.withLock(\.reasons)
    #expect(armedFirst)
    #expect(escapeIsArmed)
    #expect(reasonsBeforeSecondEscape.isEmpty)

    controller.handleEscape(mountID: mountID)
    expectNoDifference(handle.state, .awaitingCloseVeto(.escape))
    await clock.advance(by: .zero)
    expectNoDifference(vetoState.withLock(\.reasons), [.escape])
    expectNoDifference(handle.state, .presented)
    expectNoDifference(controller.entry(for: handle.id)?.context.isEscapeArmed, false)

    vetoState.withLock { state in state.decision = .allow }
    controller.handleEscape(mountID: mountID)
    expectNoDifference(handle.state, .presented)
    controller.handleEscape(mountID: mountID)
    await clock.advance(by: .zero)

    expectNoDifference(vetoState.withLock(\.reasons), [.escape, .escape])
    expectNoDifference(handle.state, .dismissing(.dismissed))
}

@MainActor @Test func presentationContextPassesGestureReasonToTheControllerVeto() async throws {
    let clock = TestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)
    let reasons = Mutex<[OverlayCloseReason]>([])
    let handle = controller.present(
        OverlayDescriptor(
            lane: .drawer,
            closeVeto: { reason in
                reasons.withLock { recorded in recorded.append(reason) }
                return .refuse
            })
    ) { Text("Drawer") }
    let foundEntry = controller.entry(for: handle.id)
    let entry = try #require(foundEntry)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)
    let foundContext = controller.entry(for: handle.id)?.context
    let context = try #require(foundContext)

    context.dismiss(reason: .gesture)
    expectNoDifference(handle.state, .awaitingCloseVeto(.gesture))
    await clock.advance(by: .zero)

    let recordedReasons = reasons.withLock { $0 }
    expectNoDifference(recordedReasons, [.gesture])
    expectNoDifference(handle.state, .presented)
}

@MainActor @Test func allowsInteractiveDismissalFalseBlocksEscapeAndBackdropTap() throws {
    let controller = OverlayController(panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let handle = controller.present(OverlayDescriptor(lane: .dialog, interaction: .modal(), allowsInteractiveDismissal: false, requiresTwoStageEscape: true)) { Text("Locked") }
    let lookedUpEntry = controller.entry(for: handle.id)
    let entry = try #require(lookedUpEntry)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)

    controller.handleEscape(mountID: mountID)
    expectNoDifference(handle.state, .presented)
    expectNoDifference(controller.entry(for: handle.id)?.context.isEscapeArmed, false)

    controller.exit(entry, mountID: mountID, reason: .backdropTap)
    controller.dismiss(id: handle.id, reason: .backdropTap)
    expectNoDifference(handle.state, .presented)

    handle.dismiss()
    expectNoDifference(handle.state, .dismissing(.dismissed))
}

// --- [PANEL_HOSTS]

@MainActor @Test func headlessPanelHostRoutesPanelAndNotchBackendsAndRePresentsOnVetoRefusal() async {
    let clock = TestClock()
    let presented = Mutex<[(UUID, PanelArchetype)]>([])
    let dismissed = Mutex<[(UUID, Bool)]>([])
    let controller = OverlayController(
        clock: OverlayClock(clock),
        panelHost: .headless(
            onPresent: { id, archetype, _ in presented.withLock { records in records.append((id, archetype)) } },
            onDismiss: { id, animated in dismissed.withLock { records in records.append((id, animated)) } }))
    controller.attach(UUID(), active: true)

    let vetoDecision = Mutex<OverlayCloseDecision>(.refuse)
    let hud = controller.present(OverlayDescriptor(lane: .hud, interaction: .passive, closeVeto: { _ in vetoDecision.withLock { decision in decision } })) { Text("HUD") }
    let notch = controller.present(OverlayDescriptor(lane: .notch, interaction: .passive)) { Text("Notch") }

    let initialPresentations = presented.withLock { records in records }
    let routedHUD = initialPresentations.contains { record in record.0 == hud.id && record.1 == .hud }
    let routedNotch = initialPresentations.contains { record in record.0 == notch.id && record.1 == .notch }
    #expect(routedHUD)
    #expect(routedNotch)

    hud.dismiss()
    await clock.advance(by: .zero)
    let hudRestoredAfterRefusal = hud.state == .presented
    let rePresentedCount = presented.withLock { records in records.count { record in record.0 == hud.id } }
    let hudPresentedTwice = rePresentedCount == 2
    #expect(hudRestoredAfterRefusal)
    #expect(hudPresentedTwice)

    vetoDecision.withLock { decision in decision = .allow }
    hud.dismiss()
    await clock.advance(by: .zero)
    let hudDismissed = dismissed.withLock { records in records.contains { record in record.0 == hud.id } }
    #expect(hudDismissed)
}

@MainActor @Test func synchronousPanelCallbacksDrainAfterTheCurrentPresentation() {
    let controller = OverlayController(panelHost: .headless())
    let calls = Mutex<[String]>([])
    controller.panelHost = .headless(
        onPresent: { [weak controller] _, _, _ in
            calls.withLock { recorded in recorded.append("present began") }
            controller?.dismissAll(in: .hud)
            calls.withLock { recorded in recorded.append("present ended") }
        }, onDismiss: { _, _ in calls.withLock { recorded in recorded.append("dismiss") } })
    controller.attach(UUID(), active: true)

    let handle = controller.present(OverlayDescriptor(lane: .hud)) { Text("HUD") }

    let recordedCalls = calls.withLock { $0 }
    expectNoDifference(recordedCalls, ["present began", "present ended", "dismiss"])
    expectNoDifference(handle.state, .finished(.dismissed))
}

// --- [TIMING]

@MainActor @Test func delayAndDebounceRespectTestClockAndSuspendTimeoutOnHoverAndSleep() async throws {
    let clock = TestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let firstDebounced = controller.present(OverlayDescriptor(lane: .toast, debounce: .milliseconds(200), debounceKey: "search", timeout: .seconds(1))) { Text("First") }
    await clock.advance(by: .milliseconds(100))
    expectNoDifference(firstDebounced.state, .queued)

    let secondDebounced = controller.present(OverlayDescriptor(lane: .toast, debounce: .milliseconds(200), debounceKey: "search", timeout: .seconds(1))) { Text("Second") }
    expectNoDifference(firstDebounced.state, .finished(.replaced))
    expectNoDifference(secondDebounced.state, .queued)

    await clock.advance(by: .milliseconds(150))
    expectNoDifference(secondDebounced.state, .queued)

    await clock.advance(by: .milliseconds(50))
    expectNoDifference(secondDebounced.state, .presenting)

    let entry = try #require(controller.entry(for: secondDebounced.id), "Missing debounced entry")
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)
    expectNoDifference(secondDebounced.state, .presented)

    await clock.advance(by: .milliseconds(400))
    controller.hover(true, over: entry, mountID: mountID)
    await clock.advance(by: .seconds(5))
    expectNoDifference(secondDebounced.state, .presented)

    controller.hover(false, over: entry, mountID: mountID)
    controller.setRenderActivity(.paused)
    await clock.advance(by: .seconds(5))
    expectNoDifference(secondDebounced.state, .presented)

    controller.setRenderActivity(.active)
    await clock.advance(by: .milliseconds(599))
    expectNoDifference(secondDebounced.state, .presented)

    await clock.advance(by: .milliseconds(1))
    expectNoDifference(secondDebounced.state, .dismissing(.timedOut))
    controller.didRemove(entry, mountID: mountID)
    expectNoDifference(secondDebounced.state, .finished(.timedOut))
}

@MainActor @Test func observeSleepGatePausesAndResumesTimeoutsDeterministically() async throws {
    let clock = TestClock()
    let gate = SurfaceSleepGate(initialState: .awake)
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)
    controller.observeSleepGate(gate)

    let handle = controller.present(OverlayDescriptor(lane: .toast, timeout: .seconds(1))) { Text("Toast") }
    let foundEntry = controller.entry(for: handle.id)
    let entry = try #require(foundEntry)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)

    await clock.advance(by: .milliseconds(500))
    gate.setSession(.screenLocked)
    await Task.yield()
    await clock.advance(by: .seconds(10))
    expectNoDifference(handle.state, .presented)

    gate.setSession(.available)
    await Task.yield()
    await clock.advance(by: .milliseconds(500))
    expectNoDifference(handle.state, .dismissing(.timedOut))
}

// --- [OBSERVATION]

@MainActor @Test func perLaneObservationIsolatesUnrelatedLanes() {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    let toastDidChange = Atomic(false)
    withObservationTracking {
        _ = controller.slots(in: .toast)
    } onChange: {
        toastDidChange.store(true, ordering: .relaxed)
    }

    _ = controller.present(OverlayDescriptor(lane: .hud, interaction: .passive)) { Text("HUD") }
    let didChangeAfterHUD = toastDidChange.load(ordering: .relaxed)
    #expect(!didChangeAfterHUD)

    _ = controller.present(OverlayDescriptor(lane: .toast)) { Text("Toast") }
    let didChangeAfterToast = toastDidChange.load(ordering: .relaxed)
    #expect(didChangeAfterToast)
}

@MainActor @Test func bandObservationAndDisarmEscapeAndCanvasClipWorkDeterministically() throws {
    let controller = OverlayController(panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let toastBandChanged = Atomic(false)
    withObservationTracking {
        _ = controller.entries(in: .toast)
    } onChange: {
        toastBandChanged.store(true, ordering: .relaxed)
    }

    _ = controller.present(OverlayDescriptor(lane: .hud, interaction: .passive)) { Text("HUD") }
    let ignoredHUDChange = !toastBandChanged.load(ordering: .relaxed)
    #expect(ignoredHUDChange)

    let handle = controller.present(OverlayDescriptor(lane: .toast, requiresTwoStageEscape: true)) { Text("Toast") }
    let lookedUpEntry = controller.entry(for: handle.id)
    let entry = try #require(lookedUpEntry)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)
    let observedToastBandChange = toastBandChanged.load(ordering: .relaxed)
    #expect(observedToastBandChange)

    controller.handleEscape(mountID: mountID)
    expectNoDifference(controller.entry(for: handle.id)?.context.isEscapeArmed, true)
    controller.entry(for: handle.id)?.context.disarmEscape()
    expectNoDifference(controller.entry(for: handle.id)?.context.isEscapeArmed, false)

    let clampedSize = OverlayCanvasClip.clamp(CGSize(width: -5, height: 100_000))
    let clampedInfinity = OverlayCanvasClip.clamp(CGSize(width: CGFloat.infinity, height: CGFloat.nan))
    let clampedValue = OverlayCanvasClip.clamp(100_000 as CGFloat?)
    let clampedNil = OverlayCanvasClip.clamp(nil as CGFloat?)
    expectNoDifference(clampedSize, CGSize(width: 0, height: OverlayCanvasClip.maximumExtent))
    expectNoDifference(clampedInfinity, CGSize(width: OverlayCanvasClip.maximumExtent, height: OverlayCanvasClip.maximumExtent))
    expectNoDifference(clampedValue, OverlayCanvasClip.maximumExtent)
    expectNoDifference(clampedNil, 0)
}

@MainActor @Test func presentResultCompletesWithTypedOutputAndPublishesSnapshot() async throws {
    let clock = TestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    controller.attach(UUID(), active: true)

    let handle = controller.presentResult(OverlayDescriptor<Int>(lane: .dialog)) { _ in Text("Pick") }
    let snapshot = controller.snapshot()
    expectNoDifference(snapshot.lanes[.dialog]?.active.first?.id, handle.id)

    handle.complete(42)
    let outcome = try await handle.waitUntilFinished()
    expectNoDifference(outcome, .completed(42))
}

@MainActor @Test func controllerEventsTracksVetoAndSuppressesPostInvalidateLeaseRelease() async throws {
    let clock = TestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    let stream = controller.events()

    let mountID = UUID()
    controller.attach(mountID, active: true)
    var lease: SurfaceLease? = controller.acquireSurfaceLease(lane: .hud, priority: 5)

    let vetoDecision = Mutex<OverlayCloseDecision>(.refuse)
    let handle = controller.present(OverlayDescriptor(lane: .dialog, interaction: .modal(), closeVeto: { _ in vetoDecision.withLock { decision in decision } })) { Text("Dialog") }
    let lookedUpEntry = controller.entry(for: handle.id)
    let entry = try #require(lookedUpEntry)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)

    handle.dismiss()
    await clock.advance(by: .zero)
    vetoDecision.withLock { decision in decision = .allow }
    handle.dismiss()
    await clock.advance(by: .zero)
    controller.didRemove(entry, mountID: mountID)
    controller.detach(mountID)
    controller.invalidate()
    lease.take()?.release()
    let events = await Array(stream)
    let hasAttached = events.contains(.attached(mountID: mountID))
    let hasDetached = events.contains(.detached(mountID: mountID))
    let hasPresented = events.contains(.presented(id: handle.id, lane: .dialog))
    let hasRefusedVeto = events.contains(.vetoEvaluated(id: handle.id, reason: .programmatic, decision: .refuse))
    let hasAllowedVeto = events.contains(.vetoEvaluated(id: handle.id, reason: .programmatic, decision: .allow))
    let hasInvalidated = events.contains(.invalidated)
    let hasLeaseReleased = events.contains { event in
        switch event {
        case .leaseReleased: true
        default: false
        }
    }
    #expect(hasAttached)
    #expect(hasDetached)
    #expect(hasPresented)
    #expect(hasRefusedVeto)
    #expect(hasAllowedVeto)
    #expect(hasInvalidated)
    #expect(!hasLeaseReleased)
}
