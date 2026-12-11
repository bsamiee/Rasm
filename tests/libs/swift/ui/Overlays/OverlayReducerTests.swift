internal import Clocks
internal import Foundation
internal import Interaction
internal import Motion
internal import Observation
internal import SwiftUI
internal import Synchronization
internal import Testing
internal import TestSupport
internal import Windowing

@testable import Overlays

// --- [OPERATIONS] ----------------------------------------------------------------------

@Test
func overlayBandOrdersToastsAboveModals() {
    let bands = OverlayBand.allCases
    let isSorted = bands == bands.sorted()
    let toastAboveModal = OverlayBand.toast > .modal
    let modalAboveBackdrop = OverlayBand.modal > .backdrop
    let backdropAboveFloating = OverlayBand.backdrop > .floating
    let tooltipAboveHUD = OverlayBand.tooltip > .hud
    let notchAboveTooltip = OverlayBand.notch > .tooltip
    #expect(isSorted)
    #expect(toastAboveModal)
    #expect(modalAboveBackdrop)
    #expect(backdropAboveFloating)
    #expect(tooltipAboveHUD)
    #expect(notchAboveTooltip)
}

@Test
func allElevenLanesProvideConsistentSemanticDefaults() {
    let hasElevenLanes = OverlayLane.allCases.count == 11
    let toastAboveSheet = OverlayLane.toast.defaultBand > OverlayLane.sheet.defaultBand
    let bannerAboveDialog = OverlayLane.banner.defaultBand > OverlayLane.dialog.defaultBand
    let tooltipPanel = OverlayLane.tooltip.defaultBackend == .panel(.tooltip)
    let hudPanel = OverlayLane.hud.defaultBackend == .panel(.hud)
    let launcherPanel = OverlayLane.floatingPanel.defaultBackend == .panel(.launcher)
    let dialogQueue = OverlayLane.dialog.defaultQueue == .oneByOneWaitFinish
    let hudQueue = OverlayLane.hud.defaultQueue == .priorityClaims(capacity: 1)
    #expect(hasElevenLanes)
    #expect(toastAboveSheet)
    #expect(bannerAboveDialog)
    #expect(tooltipPanel)
    #expect(hudPanel)
    #expect(launcherPanel)
    #expect(dialogQueue)
    #expect(hudQueue)
}

@Test
func overlayReducerIsPureAndDeterministicAcrossIdenticalInputs() {
    let mountID = UUID()
    let requestID = UUID()
    let now = OverlayInstant(offset: .seconds(5))
    let request = OverlayRequestState(
        id: requestID,
        lane: .dialog,
        band: .modal,
        backend: .inWindow,
        placement: .center,
        priority: 1,
        queue: .oneByOneWaitFinish,
        interaction: .modal(),
    )

    var firstState = OverlayReducerState()
    var secondState = OverlayReducerState()
    let firstAttach = OverlayReducer.reduce(&firstState, event: .attach(mountID: mountID, isActive: true, clickThrough: false, now: now))
    let secondAttach = OverlayReducer.reduce(&secondState, event: .attach(mountID: mountID, isActive: true, clickThrough: false, now: now))
    let firstSubmit = OverlayReducer.reduce(&firstState, event: .submit(request, now: now))
    let secondSubmit = OverlayReducer.reduce(&secondState, event: .submit(request, now: now))

    let statesIdentical = firstState == secondState
    let attachEffectsIdentical = firstAttach == secondAttach
    let submitEffectsIdentical = firstSubmit == secondSubmit
    let monotonicActivation = firstState.activationID == 1
    #expect(statesIdentical)
    #expect(attachEffectsIdentical)
    #expect(submitEffectsIdentical)
    #expect(monotonicActivation)
}

@Test
func overlayGestureEvaluatesDragAndWheelDismissWithAbandonedGestureReset() throws {
    guard case .dragDismiss(let bottomDrag) = OverlayGesture.dragDismiss(edge: .bottom, threshold: 40),
        case .dragDismiss(let leadingDrag) = OverlayGesture.dragDismiss(edge: .leading, threshold: 30),
        case .wheelDismiss(let verticalWheel) = OverlayGesture.wheelDismiss(axis: .vertical, threshold: 44)
    else {
        Issue.record("Expected drag and wheel dismiss gestures")
        return
    }

    #expect(bottomDrag.shouldDismiss(for: CGSize(width: 0, height: 40)))
    #expect(!bottomDrag.shouldDismiss(for: CGSize(width: 0, height: 39)))
    #expect(leadingDrag.shouldDismiss(for: CGSize(width: -35, height: 0)))
    #expect(!leadingDrag.shouldDismiss(for: CGSize(width: 35, height: 0)))

    let firstGesture = try #require(
        verticalWheel.evaluating(
            sample: WheelSample(delta: 30, isPrecise: true, phase: .began, timestamp: 1),
            sequence: .idle,
            accumulated: 0,
        )
    )
    let endedWithoutMomentum = try #require(
        verticalWheel.evaluating(
            sample: WheelSample(delta: 0, isPrecise: true, phase: .ended, timestamp: 1.05),
            sequence: firstGesture.sequence,
            accumulated: firstGesture.accumulated,
        )
    )
    #expect(!endedWithoutMomentum.shouldDismiss)

    let separateGesture = try #require(
        verticalWheel.evaluating(
            sample: WheelSample(delta: 25, isPrecise: true, phase: .began, timestamp: 5),
            sequence: endedWithoutMomentum.sequence,
            accumulated: endedWithoutMomentum.accumulated,
        )
    )
    let resetAccumulation = separateGesture.accumulated == 25
    #expect(resetAccumulation)
    #expect(!separateGesture.shouldDismiss)

    let crossingThreshold = try #require(
        verticalWheel.evaluating(
            sample: WheelSample(delta: 20, isPrecise: true, phase: .changed, timestamp: 5.02),
            sequence: separateGesture.sequence,
            accumulated: separateGesture.accumulated,
        )
    )
    #expect(crossingThreshold.shouldDismiss)
    let resetAfterDismiss = crossingThreshold.sequence == .idle && crossingThreshold.accumulated == 0
    #expect(resetAfterDismiss)
}

@MainActor @Test
func twoStageEscapeArmsFirstThenEvaluatesCloseVeto() async {
    let clock = makeTestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let vetoState = Mutex<(reasons: [OverlayCloseReason], decision: OverlayCloseDecision)>(([], .refuse))

    let descriptor = OverlayDescriptor<Void>(
        lane: .dialog,
        interaction: .modal(),
        requiresTwoStageEscape: true,
        closeVeto: { reason in
            vetoState.withLock { state in
                state.reasons.append(reason)
                return state.decision
            }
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
    let armedFirst = handle.state == .presented
    let escapeIsArmed = controller.context(for: handle.id)?.isEscapeArmed == true
    let reasonsBeforeSecondEscape = vetoState.withLock(\.reasons)
    #expect(armedFirst)
    #expect(escapeIsArmed)
    #expect(reasonsBeforeSecondEscape.isEmpty)

    controller.handleEscape(mountID: mountID)
    let awaitingVeto = handle.state == .awaitingCloseVeto(.escape)
    #expect(awaitingVeto)
    await clock.advance(by: .zero)
    let firstVetoEscape = vetoState.withLock(\.reasons) == [.escape]
    let refusedBackToPresented = handle.state == .presented
    let escapeDisarmed = controller.context(for: handle.id)?.isEscapeArmed == false
    #expect(firstVetoEscape)
    #expect(refusedBackToPresented)
    #expect(escapeDisarmed)

    vetoState.withLock { state in state.decision = .allow }
    controller.handleEscape(mountID: mountID)
    let rearmedFirst = handle.state == .presented
    #expect(rearmedFirst)
    controller.handleEscape(mountID: mountID)
    await clock.advance(by: .zero)

    let recordedTwoEscapes = vetoState.withLock(\.reasons) == [.escape, .escape]
    let allowedDismissal = handle.state == .dismissing(.dismissed)
    #expect(recordedTwoEscapes)
    #expect(allowedDismissal)
}

@MainActor @Test
func headlessPanelHostRoutesPanelAndNotchBackendsAndRePresentsOnVetoRefusal() async {
    let clock = makeTestClock()
    let presented = Mutex<[(UUID, PanelArchetype)]>([])
    let dismissed = Mutex<[(UUID, Bool)]>([])
    let controller = OverlayController(
        clock: OverlayClock(clock),
        panelHost: .headless(
            onPresent: { id, archetype, _ in
                presented.withLock { records in records.append((id, archetype)) }
            },
            onDismiss: { id, animated in
                dismissed.withLock { records in records.append((id, animated)) }
            },
        ),
    )
    controller.attach(UUID(), active: true)

    let vetoDecision = Mutex<OverlayCloseDecision>(.refuse)
    let hud = controller.present(
        OverlayDescriptor(
            lane: .hud,
            interaction: .passive,
            closeVeto: { _ in vetoDecision.withLock { decision in decision } },
        )
    ) { Text("HUD") }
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

@MainActor @Test
func synchronousPanelCallbacksDrainAfterTheCurrentPresentation() {
    let controller = OverlayController(panelHost: .headless())
    let calls = Mutex<[String]>([])
    controller.panelHost = .headless(
        onPresent: { [weak controller] _, _, _ in
            calls.withLock { recorded in recorded.append("present began") }
            controller?.dismissAll(in: .hud)
            calls.withLock { recorded in recorded.append("present ended") }
        },
        onDismiss: { _, _ in
            calls.withLock { recorded in recorded.append("dismiss") }
        },
    )
    controller.attach(UUID(), active: true)

    let handle = controller.present(OverlayDescriptor(lane: .hud)) { Text("HUD") }

    let recordedCalls = calls.withLock { $0 }
    let callsMatch = recordedCalls == ["present began", "present ended", "dismiss"]
    let finishedDismissed = handle.state == .finished(.dismissed)
    #expect(callsMatch)
    #expect(finishedDismissed)
}

@MainActor @Test
func presentationContextPassesGestureReasonToTheControllerVeto() async throws {
    let clock = makeTestClock()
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
            },
        )
    ) { Text("Drawer") }
    let foundEntry = controller.entry(for: handle.id)
    let entry = try #require(foundEntry)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)
    let foundContext = controller.context(for: handle.id)
    let context = try #require(foundContext)

    context.dismiss(reason: .gesture)
    let awaitingGestureVeto = handle.state == .awaitingCloseVeto(.gesture)
    #expect(awaitingGestureVeto)
    await clock.advance(by: .zero)

    let recordedReasons = reasons.withLock { $0 }
    let reasonsMatch = recordedReasons == [.gesture]
    let remainedPresented = handle.state == .presented
    #expect(reasonsMatch)
    #expect(remainedPresented)
}

@MainActor @Test
func surfaceLeaseBlocksLowerPriorityAndPromotesOnRelease() async {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    var lease: SurfaceLease? = controller.acquireSurfaceLease(lane: .hud, priority: 10)
    let low = controller.present(OverlayDescriptor(lane: .hud, priority: 5, interaction: .passive)) { Text("Low") }
    let high = controller.present(OverlayDescriptor(lane: .hud, priority: 10, interaction: .passive)) { Text("High") }

    let lowQueuedInitially = low.state == .queued
    let highPresentedImmediately = high.state == .presented
    #expect(lowQueuedInitially)
    #expect(highPresentedImmediately)

    high.dismiss()
    let lowStillBlocked = low.state == .queued
    #expect(lowStillBlocked)

    lease.take()?.release()
    let lowPresentedAfterRelease = low.state == .presented
    #expect(lowPresentedAfterRelease)

    let blocked: OverlayHandle<Void>
    do {
        let ephemeral = controller.acquireSurfaceLease(lane: .notch, priority: 9)
        blocked = controller.present(OverlayDescriptor(lane: .notch, priority: 5, interaction: .passive)) { Text("Blocked") }
        let blockedWhileScoped = blocked.state == .queued
        #expect(blockedWhileScoped)
        _ = ephemeral
    }
    await Task.yield()
    let presentedOnDeinit = blocked.state == .presented
    #expect(presentedOnDeinit)
}

@MainActor @Test
func priorityClaimsPreemptsLowerPriorityActiveEntry() {
    let controller = OverlayController(panelHost: .headless())
    controller.attach(UUID(), active: true)

    let low = controller.present(
        OverlayDescriptor(lane: .toast, priority: 1, queue: .priorityClaims(capacity: 1))
    ) { Text("Low") }
    let lowPresenting = low.state == .presenting
    #expect(lowPresenting)

    let high = controller.present(
        OverlayDescriptor(lane: .toast, priority: 10, queue: .priorityClaims(capacity: 1))
    ) { Text("High") }
    let lowPreempted = low.state == .finished(.replaced)
    let highPresenting = high.state == .presenting
    #expect(lowPreempted)
    #expect(highPresenting)
}

@MainActor @Test
func delayAndDebounceRespectTestClockAndSuspendTimeoutOnHoverAndSleep() async {
    let clock = makeTestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let firstDebounced = controller.present(
        OverlayDescriptor(lane: .toast, debounce: .milliseconds(200), debounceKey: "search", timeout: .seconds(1))
    ) { Text("First") }
    await clock.advance(by: .milliseconds(100))
    let firstWaiting = firstDebounced.state == .queued
    #expect(firstWaiting)

    let secondDebounced = controller.present(
        OverlayDescriptor(lane: .toast, debounce: .milliseconds(200), debounceKey: "search", timeout: .seconds(1))
    ) { Text("Second") }
    let firstReplaced = firstDebounced.state == .finished(.replaced)
    let secondWaiting = secondDebounced.state == .queued
    #expect(firstReplaced)
    #expect(secondWaiting)

    await clock.advance(by: .milliseconds(150))
    let stillDebouncing = secondDebounced.state == .queued
    #expect(stillDebouncing)

    await clock.advance(by: .milliseconds(50))
    let promotedAfterDebounce = secondDebounced.state == .presenting
    #expect(promotedAfterDebounce)

    guard let entry = controller.entry(for: secondDebounced.id) else {
        Issue.record("Missing debounced entry")
        return
    }
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)
    let isPresented = secondDebounced.state == .presented
    #expect(isPresented)

    await clock.advance(by: .milliseconds(400))
    controller.hover(true, over: entry, mountID: mountID)
    await clock.advance(by: .seconds(5))
    let heldDuringHover = secondDebounced.state == .presented
    #expect(heldDuringHover)

    controller.hover(false, over: entry, mountID: mountID)
    controller.setRenderActivity(.paused)
    await clock.advance(by: .seconds(5))
    let heldDuringSleep = secondDebounced.state == .presented
    #expect(heldDuringSleep)

    controller.setRenderActivity(.active)
    await clock.advance(by: .milliseconds(599))
    let stillAliveBeforeTimeout = secondDebounced.state == .presented
    #expect(stillAliveBeforeTimeout)

    await clock.advance(by: .milliseconds(1))
    let dismissingAfterTimeout = secondDebounced.state == .dismissing(.timedOut)
    #expect(dismissingAfterTimeout)
    controller.didRemove(entry, mountID: mountID)
    let finishedAfterRemoval = secondDebounced.state == .finished(.timedOut)
    #expect(finishedAfterRemoval)
}

@MainActor @Test
func observeSleepGatePausesAndResumesTimeoutsDeterministically() async throws {
    let clock = makeTestClock()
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
    let heldWhileLocked = handle.state == .presented
    #expect(heldWhileLocked)

    gate.setSession(.available)
    await Task.yield()
    await clock.advance(by: .milliseconds(500))
    let timedOutAfterUnlock = handle.state == .dismissing(.timedOut)
    #expect(timedOutAfterUnlock)
}

@MainActor @Test
func perLaneObservationIsolatesUnrelatedLanes() {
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

@MainActor @Test
func presentResultCompletesWithTypedOutputAndPublishesSnapshot() async throws {
    let clock = makeTestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    controller.attach(UUID(), active: true)

    let handle = controller.presentResult(OverlayDescriptor<Int>(lane: .dialog)) { _ in
        Text("Pick")
    }
    let snapshot = controller.snapshot()
    let snapshotHasActive = snapshot.lanes[.dialog]?.active.first?.id == handle.id
    #expect(snapshotHasActive)

    handle.complete(42)
    let outcome = try await handle.waitUntilFinished()
    let completedWithValue = outcome == .completed(42)
    #expect(completedWithValue)
}

@MainActor @Test
func allowsInteractiveDismissalFalseBlocksEscapeAndBackdropTap() throws {
    let controller = OverlayController(panelHost: .headless())
    let mountID = UUID()
    controller.attach(mountID, active: true)

    let handle = controller.present(
        OverlayDescriptor(
            lane: .dialog,
            interaction: .modal(),
            allowsInteractiveDismissal: false,
            requiresTwoStageEscape: true,
        )
    ) { Text("Locked") }
    let lookedUpEntry = controller.entry(for: handle.id)
    let entry = try #require(lookedUpEntry)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)

    controller.handleEscape(mountID: mountID)
    let staysPresentedAfterEscape = handle.state == .presented
    let escapeNotArmed = controller.context(for: handle.id)?.isEscapeArmed == false
    #expect(staysPresentedAfterEscape)
    #expect(escapeNotArmed)

    controller.exit(entry, mountID: mountID, reason: .backdropTap)
    controller.dismiss(id: handle.id, reason: .backdropTap)
    let staysPresentedAfterBackdrop = handle.state == .presented
    #expect(staysPresentedAfterBackdrop)

    handle.dismiss()
    let dismissedProgrammatically = handle.state == .dismissing(.dismissed)
    #expect(dismissedProgrammatically)
}

@MainActor @Test
func priorityClaimsRespectsRefillDelayBeforePreemption() async {
    let clock = makeTestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    controller.attach(UUID(), active: true)
    let queue: OverlayQueue = .priorityClaims(capacity: 2)

    let first = controller.present(
        OverlayDescriptor(lane: .toast, priority: 5, refillDelay: .milliseconds(250), queue: queue)
    ) { Text("First") }
    let second = controller.present(
        OverlayDescriptor(lane: .toast, priority: 1, queue: queue)
    ) { Text("Second") }
    let waitingLow = controller.present(
        OverlayDescriptor(lane: .toast, priority: 0, queue: queue)
    ) { Text("Waiting") }
    let waitingQueued = waitingLow.state == .queued
    #expect(waitingQueued)

    first.dismiss()
    let third = controller.present(
        OverlayDescriptor(lane: .toast, priority: 100, queue: queue)
    ) { Text("Third") }
    let heldDuringCooldown = third.state == .queued
    let secondStaysActiveDuringCooldown = second.state == .presenting
    #expect(heldDuringCooldown)
    #expect(secondStaysActiveDuringCooldown)

    await clock.advance(by: .milliseconds(249))
    let stillHeldBeforeRefillCompletes = third.state == .queued
    #expect(stillHeldBeforeRefillCompletes)

    await clock.advance(by: .milliseconds(1))
    let promotedAfterCooldown = third.state == .presenting
    #expect(promotedAfterCooldown)
}

@MainActor @Test
func controllerEventsTracksVetoAndSuppressesPostInvalidateLeaseRelease() async throws {
    let clock = makeTestClock()
    let controller = OverlayController(clock: OverlayClock(clock), panelHost: .headless())
    let collected = Mutex<[OverlayControllerEvent]>([])
    let stream = controller.events()
    let collector = Task { @MainActor in
        for await event in stream {
            collected.withLock { events in events.append(event) }
        }
    }
    await Task.yield()

    let mountID = UUID()
    controller.attach(mountID, active: true)
    var lease: SurfaceLease? = controller.acquireSurfaceLease(lane: .hud, priority: 5)

    let vetoDecision = Mutex<OverlayCloseDecision>(.refuse)
    let handle = controller.present(
        OverlayDescriptor(
            lane: .dialog,
            interaction: .modal(),
            closeVeto: { _ in vetoDecision.withLock { decision in decision } },
        )
    ) { Text("Dialog") }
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
    await collector.value

    let events = collected.withLock { list in list }
    let hasAttached = events.contains(.attached(mountID: mountID))
    let hasDetached = events.contains(.detached(mountID: mountID))
    let hasPresented = events.contains(.presented(id: handle.id, lane: .dialog))
    let hasRefusedVeto = events.contains(.vetoEvaluated(id: handle.id, reason: .programmatic, decision: .refuse))
    let hasAllowedVeto = events.contains(.vetoEvaluated(id: handle.id, reason: .programmatic, decision: .allow))
    let hasInvalidated = events.contains(.invalidated)
    let hasLeaseReleased = events.contains(where: { event in
        if case .leaseReleased = event { return true }
        return false
    })
    #expect(hasAttached)
    #expect(hasDetached)
    #expect(hasPresented)
    #expect(hasRefusedVeto)
    #expect(hasAllowedVeto)
    #expect(hasInvalidated)
    #expect(!hasLeaseReleased)
}

@MainActor @Test
func bandObservationAndDisarmEscapeAndCanvasClipWorkDeterministically() throws {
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

    let handle = controller.present(
        OverlayDescriptor(lane: .toast, requiresTwoStageEscape: true)
    ) { Text("Toast") }
    let lookedUpEntry = controller.entry(for: handle.id)
    let entry = try #require(lookedUpEntry)
    controller.install(entry, mountID: mountID)
    controller.didPresent(entry, mountID: mountID)
    let observedToastBandChange = toastBandChanged.load(ordering: .relaxed)
    #expect(observedToastBandChange)

    controller.handleEscape(mountID: mountID)
    let isArmed = controller.context(for: handle.id)?.isEscapeArmed == true
    #expect(isArmed)
    controller.context(for: handle.id)?.disarmEscape()
    let isDisarmed = controller.context(for: handle.id)?.isEscapeArmed == false
    #expect(isDisarmed)

    let clampedSize = OverlayCanvasClip.clamp(CGSize(width: -5, height: 100_000))
    let clampedInfinity = OverlayCanvasClip.clamp(CGSize(width: CGFloat.infinity, height: CGFloat.nan))
    let clampedValue = OverlayCanvasClip.clamp(100_000 as CGFloat?)
    let clampedNil = OverlayCanvasClip.clamp(nil as CGFloat?)
    let expectedSize = clampedSize == CGSize(width: 0, height: OverlayCanvasClip.maximumExtent)
    let expectedInfinity = clampedInfinity == CGSize(width: OverlayCanvasClip.maximumExtent, height: OverlayCanvasClip.maximumExtent)
    let expectedValue = clampedValue == OverlayCanvasClip.maximumExtent
    let expectedNil = clampedNil == 0
    #expect(expectedSize)
    #expect(expectedInfinity)
    #expect(expectedValue)
    #expect(expectedNil)
}
