internal import Algorithms
internal import AsyncAlgorithms
internal import Clocks
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Synchronization
internal import Testing

@testable import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let desk = WindowState(screenVisibleFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800))

@MainActor private func attachedController(clock: any Clock<Duration> = ContinuousClock(), host: PanelHost = PanelHost(offscreen: desk)) -> OverlayController {
    let controller = OverlayController(clock: clock, host: host)
    controller.enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
    return controller
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Test func presentedContentAnswersItsCaller() async throws {
    let controller = attachedController()
    let question = Task.immediate { await controller.present(.dialog) { (_: Overlay.Reply<Int>) in Text("Pick") } }
    let presentation = try #require(controller.presentations(in: .dialog).first)
    Overlay.Reply<Int>(presentation: presentation)(42)
    let answer = await question.value
    expectNoDifference(answer, 42)
}

@MainActor @Test func refusedAnswerIsForgotten() async {
    let clock = TestClock()
    let controller = attachedController(clock: clock)
    let refuses = Mutex(true)
    let presentation = controller.present(Overlay(.dialog) { $0.shouldClose = { _ in !refuses.withLock(\.self) } }) { Text("Draft") }
    let reply = Overlay.Reply<Int>(presentation: presentation)
    reply(1)
    await clock.advance(by: .zero)
    refuses.withLock { $0 = false }
    presentation.dismiss(animated: false)
    await clock.advance(by: .zero)
    let answer = await reply.value()
    expectNoDifference(answer, nil)
}

@MainActor @Test func cancelledCallerTakesItsOverlayAway() async {
    let controller = attachedController()
    let question = Task.immediate { await controller.present(.dialog) { (_: Overlay.Reply<Int>) in Text("Pick") } }
    question.cancel()
    let answer = await question.value
    expectNoDifference(answer, nil)
    expectNoDifference(controller.presentations(in: .dialog), [])
}

@MainActor @Test func updatedContentKeepsItsPresentation() {
    let controller = attachedController()
    let presentation = controller.present(.toast) { Text("40%") }
    let content = presentation.content
    let changed = Atomic(false)
    withObservationTracking {
        _ = content.view
    } onChange: {
        changed.store(true, ordering: .relaxed)
    }
    presentation.update { Text("50%") }
    expectNoDifference(changed.load(ordering: .relaxed), true)
    expectNoDifference(controller.presentations(in: .toast), [presentation])
}

@MainActor @Test func readerOfOneLaneMissesTheOthers() {
    let controller = attachedController()
    let changed = Atomic(false)
    withObservationTracking {
        _ = controller.presentations(in: .toast)
    } onChange: {
        changed.store(true, ordering: .relaxed)
    }
    controller.present(.hud) { Text("Volume") }
    expectNoDifference(changed.load(ordering: .relaxed), false)
    controller.present(.toast) { Text("Saved") }
    expectNoDifference(changed.load(ordering: .relaxed), true)
}

@MainActor @Test func panelOverlayOpensAPanelAndClosesIt() {
    let calls = Mutex<[String]>([])
    let host = PanelHost(offscreen: desk, present: { _, _ in calls.withLock { $0.append("present") } }, dismiss: { _ in calls.withLock { $0.append("dismiss") } })
    let controller = attachedController(host: host)
    let presentation = controller.present(.hud) { Text("Volume") }
    presentation.dismiss(animated: false)
    expectNoDifference(calls.withLock(\.self), ["present", "dismiss"])
    expectNoDifference(presentation.phase, .finished(.dismissed(.programmatic)))
}

@MainActor @Test(arguments: [(Overlay.Lane.Panels.shared, 1), (.separate(), 2)]) func laneOpensAPanelForAllItsCardsOrForEach(_ panels: Overlay.Lane.Panels, count: Int) {
    let calls = Mutex<[String]>([])
    let host = PanelHost(offscreen: desk, present: { _, _ in calls.withLock { $0.append("present") } }, dismiss: { _ in calls.withLock { $0.append("dismiss") } })
    let controller = attachedController(host: host)
    let notice = Overlay(.toast) { ($0.placement, $0.lane.panels) = (.panel(.hud, at: .screen(.top)), panels) }
    let shown = (0..<2).map { _ in controller.present(notice, animated: false) { Text("Saved") } }
    expectNoDifference(shown.map(\.phase.isLive), [true, true])
    controller.invalidate()
    expectNoDifference(calls.withLock(\.self), Array(repeating: "present", count: count) + Array(repeating: "dismiss", count: count))
}

@MainActor @Test func sharedPanelTakesClicksWhereItsCardsAre() {
    let controller = attachedController(host: PanelHost(offscreen: desk, present: { _, _ in }, dismiss: { _ in }))
    let notice = Overlay(.toast) { ($0.placement, $0.lane.panels) = (.panel(.hud, at: .screen(.top)), .shared) }
    let card = controller.present(notice, animated: false) { Text("Saved") }
    controller.place(card.id, at: CGRect(x: 0, y: 0, width: 100, height: 40))
    let (over, below) = (CGPoint(x: 50, y: 20), CGPoint(x: 50, y: 60))
    expectNoDifference([over, below].map { point in controller.hasCard(at: point, inPanelOf: notice.lane.id) }, [true, false])
    expectNoDifference(controller.hasCard(at: over), false)
}

@MainActor @Test(.timeLimit(.minutes(1))) func cardDrawnByItsReaderIsPresentedAndOpensNoPanel() async {
    let controller = attachedController(host: PanelHost(offscreen: desk, present: { _, _ in Issue.record("A panel opened") }))
    let presentation = controller.present(.peek, animated: false) { Text("Volume") }
    let isPresented = await presentation.isPresented()
    expectNoDifference(isPresented, true)
    expectNoDifference(controller.cards, [])
}

@MainActor @Test func droppedHoldFreesItsLane() async {
    let controller = attachedController()
    let events = controller.events()
    let reservation: Overlay.Reservation
    do {
        let hold = controller.reserve(.toast, priority: 1)
        reservation = hold.reservation
    }
    let isReleased = await events.contains(.released(reservation))
    #expect(isReleased)
}

@MainActor @Test func eventsNameEachStepOnce() async {
    let controller = OverlayController(host: PanelHost(offscreen: desk))
    let events = controller.events()
    controller.enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
    let presentation = controller.present(.hud) { Text("Volume") }
    presentation.dismiss(animated: false)
    controller.invalidate()
    let received = await Array(events)
    expectNoDifference(received, [.attached, .presented(presentation.id, in: .hud), .finished(presentation.id, in: .hud, .dismissed(.programmatic)), .invalidated])
}

@Test func swipeDismissesPastItsDistanceTowardItsEdgeAlone() {
    let rows: [(Overlay.Swipe, CGSize, LayoutDirection, Bool)] = [
        (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: 39), .leftToRight, false), (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: 40), .leftToRight, true),
        (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: -40), .leftToRight, false), (.init(toward: .leading, distance: 30), CGSize(width: -30, height: 0), .leftToRight, true),
        (.init(toward: .leading, distance: 30), CGSize(width: -30, height: 0), .rightToLeft, false), (.init(toward: [.top, .trailing], distance: 30), CGSize(width: 30, height: 0), .leftToRight, true),
        (.init(toward: .bottom, distance: 40), CGSize(width: 60, height: 50), .leftToRight, false), (.init(toward: [.top, .trailing], distance: 30), CGSize(width: 30, height: -30), .leftToRight, true)
    ]
    expectNoDifference(rows.map { swipe, translation, direction, _ in swipe.dismisses(at: translation, layoutDirection: direction) }, rows.map(\.3))
}

@MainActor @Test func openerHearsTheEndOnce() {
    let controller = attachedController()
    var reasons: [Overlay.EndReason] = []
    let presentation = controller.present(.dialog, onEnd: { reason in reasons.append(reason) }, content: { Text("Draft") })
    presentation.dismiss(.escape)
    expectNoDifference(reasons, [.dismissed(.escape)])
}

@MainActor @Test func callbackThatAlwaysAsksAgainEndsItsTurn() {
    var shows = 0
    var controller: OverlayController?
    let host = PanelHost(
        offscreen: desk,
        present: { _, _ in
            shows += 1
            controller?.present(.hud) { Text("Again") }
        })
    controller = attachedController(host: host)
    controller?.present(.hud) { Text("First") }
    #expect(shows < 1000)
    controller?.invalidate()
}

@MainActor @Test func unreadEventsKeepTheNewestAlone() async {
    let controller = attachedController()
    let events = controller.events(bufferingNewest: 2)
    let ids = (0..<5).map { _ in controller.reserve(.toast).reservation }
    controller.invalidate()
    let kept = await Array(events)
    #expect(kept.count == 2 && kept.last == .invalidated, "\(ids.count) reservations")
}

@MainActor @Test func presenterMayDismissWhileItPresents() {
    let calls = Mutex<[String]>([])
    var controller: OverlayController?
    let host = PanelHost(
        offscreen: desk,
        present: { _, _ in
            calls.withLock { $0.append("present began") }
            controller?.dismiss(in: .hud, animated: false)
            calls.withLock { $0.append("present ended") }
        }, dismiss: { _ in calls.withLock { $0.append("dismiss") } })
    controller = attachedController(host: host)
    let presentation = controller?.present(.hud) { Text("Volume") }
    expectNoDifference(calls.withLock(\.self), ["present began", "present ended", "dismiss"])
    expectNoDifference(presentation?.phase, .finished(.dismissed(.programmatic)))
}

@MainActor @Test func nearerDeadlineMovesTheAlarm() async {
    let clock = TestClock()
    let controller = attachedController(clock: clock)
    let shown = [10, 1].map { seconds in controller.present(Overlay(.hud) { ($0.lane.capacity, $0.timeout) = (2, .seconds(seconds)) }) { Text("Volume") } }
    await clock.advance(by: .seconds(1))
    expectNoDifference(shown.map(\.phase.endReason), [nil, .timedOut])
}

@MainActor @Test func answerIsLostWhereTheCardIsTakenBeforeItMayClose() async {
    let clock = TestClock()
    let controller = attachedController(clock: clock)
    let presentation = controller.present(Overlay(.dialog) { $0.shouldClose = { _ in (try? await clock.sleep(for: .seconds(60))) != nil } }) { Text("Draft") }
    let reply = Overlay.Reply<Int>(presentation: presentation)
    reply(1)
    expectNoDifference(presentation.phase, .confirmingClose(.programmatic))
    controller.invalidate()
    let answer = await reply.value()
    expectNoDifference(answer, nil)
}

@MainActor @Test(.timeLimit(.minutes(1))) func requestTakenBackBeforeItsTurnWasNeverPresented() async {
    let controller = OverlayController(host: PanelHost(offscreen: desk))
    let presentation = controller.present(.dialog) { Text("Pick") }
    presentation.dismiss()
    let wasPresented = await presentation.isPresented()
    expectNoDifference(wasPresented, false)
}

@MainActor @Test func contentOfAnotherControllerOwnsNothingHere() {
    let (outer, controller) = (attachedController(), attachedController())
    let presentation = controller.present(.toast, from: outer.present(.dialog) { Text("Pick") }) { Text("Saved") }
    expectNoDifference(presentation.phase.isLive, true)
}

@MainActor @Test(.timeLimit(.minutes(1))) func releasedControllerEndsEveryCardOnceItsOwnerIsDone() async {
    var opened: [Overlay.Presentation] = []
    var controller: OverlayController? = attachedController()
    func open(_: Overlay.EndReason) {
        controller.map { controller in opened.append(controller.present(.toast, onEnd: open) { Text("Again") }) }
        opened.last?.dismiss(animated: false)
        controller.map { controller in opened.append(controller.present(.toast) { Text("Saved") }) }
    }
    open(.replaced)
    controller = nil
    #expect(opened.count > 2)
    expectNoDifference(opened.last?.phase.endReason, nil)
    _ = await opened.last?.ended()
    expectNoDifference(opened.count(where: { $0.phase.endReason == nil }), 0)
}

@MainActor @Test func cardKnowsHowManyStandInFrontOfIt() {
    let controller = attachedController()
    let shown = (0..<3).map { _ in controller.present(.toast) { Text("Saved") } }
    expectNoDifference(shown.map(\.depth), [2, 1, 0])
    shown[1].dismiss()
    expectNoDifference(shown.map(\.depth), [1, 1, 0])
}

@Test(arguments: [(UnitPoint.bottom, [30, 20, 0], 70), (.top, [0, 10, 0], 70)] as [(UnitPoint, [CGFloat], CGFloat)]) func foldedDeckStaysWithinItsEdge(
    _ placement: UnitPoint, tops: [CGFloat], height: CGFloat
) {
    let sizes = [40, 40, 70].map { CGSize(width: 100, height: $0) }
    let arranged = Overlay.Deck(peek: 10).arranged(sizes, at: placement)
    expectNoDifference(arranged.frames.map(\.minY), tops)
    expectNoDifference(arranged.size, CGSize(width: 100, height: height))
}

@Test(arguments: [(UnitPoint.bottom, CGFloat(380)), (.top, 600), (.bottomTrailing, 600)]) func cardsRestAboveTheBarsTheyWouldCover(_ placement: UnitPoint, floor: CGFloat) {
    let bars = [CGRect(x: 100, y: 390, width: 200, height: 90), CGRect(x: 100, y: 500, width: 200, height: 80)].map { OverlayBar(frame: $0, edges: .bottom) }
    let room = bars.room(for: CGSize(width: 100, height: 60), in: CGRect(x: 0, y: 0, width: 600, height: 600), at: placement, gap: 10)
    expectNoDifference(room, CGRect(x: 0, y: 0, width: 600, height: floor))
}

@Test func shortScrollsDoNotAddUp() {
    let swipe = Overlay.Swipe(toward: .bottom, distance: 40)
    let samples = [
        WheelSample(delta: 30, isPrecise: true, phase: .began, timestamp: 1), WheelSample(delta: 0, isPrecise: true, phase: .ended, timestamp: 1.05),
        WheelSample(delta: 25, isPrecise: true, phase: .began, timestamp: 5), WheelSample(delta: 14, isPrecise: true, phase: .changed, timestamp: 5.02),
        WheelSample(delta: 1, isPrecise: true, phase: .changed, timestamp: 5.04)
    ]
    let dismissals = samples.reductions((wheel: WheelSequence<CGFloat>.idle, dismisses: false, isConsumed: false)) { step, sample in
        swipe.receiving(sample, after: step.wheel, layoutDirection: .leftToRight)
    }.dropFirst().map(\.dismisses)
    expectNoDifference(dismissals, [false, false, false, false, true])
}
