internal import Clocks
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Synchronization
internal import Testing

@testable import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor private func attachedController(clock: any Clock<Duration> = ContinuousClock(), presenter: SurfacePanelPresenter = .headless) -> OverlayController {
    let controller = OverlayController(clock: clock, presenter: presenter)
    controller.enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
    return controller
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Test func presentedContentAnswersItsCaller() async {
    let controller = attachedController()
    let answer: Int? = await controller.present(.dialog) { reply in
        Task { reply(42) }
        return Text("Pick")
    }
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
    await expectNoDifference(reply.value(), nil)
}

@MainActor @Test func cancelledCallerTakesItsOverlayAway() async {
    let controller = attachedController()
    let question = Task { await controller.present(.dialog) { (_: Overlay.Reply<Int>) in Text("Pick") } }
    await Task.yield()
    question.cancel()
    await expectNoDifference(question.value, nil)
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
    #expect(changed.load(ordering: .relaxed))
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
    #expect(!changed.load(ordering: .relaxed))
    controller.present(.toast) { Text("Saved") }
    #expect(changed.load(ordering: .relaxed))
}

@MainActor @Test func panelOverlayOpensAPanelAndClosesIt() {
    let calls = Mutex<[String]>([])
    let presenter = SurfacePanelPresenter(
        offscreen: .detached, present: { _, profile in calls.withLock { $0.append("present \(profile.archetype)") } }, dismiss: { _ in calls.withLock { $0.append("dismiss") } })
    let controller = attachedController(presenter: presenter)
    let presentation = controller.present(.hud) { Text("Volume") }
    presentation.dismiss(animated: false)
    expectNoDifference(calls.withLock(\.self), ["present hud", "dismiss"])
    expectNoDifference(presentation.phase, .finished(.dismissed(.programmatic)))
}

@MainActor @Test func droppedHoldFreesItsLane() async {
    let controller = attachedController()
    let events = controller.events()
    let reservation: Overlay.Reservation
    do {
        let hold = controller.reserve(.toast, priority: 1)
        reservation = hold.reservation
    }
    let first = await events.first { $0 == .released(reservation) }
    expectNoDifference(first, .released(reservation))
}

@MainActor @Test func eventsNameEachStepOnce() async {
    let controller = OverlayController(presenter: .headless)
    let events = controller.events()
    controller.enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
    let presentation = controller.present(.hud) { Text("Volume") }
    presentation.dismiss(animated: false)
    controller.invalidate()
    await expectNoDifference(Array(events), [.attached, .presented(presentation.id, in: .hud), .finished(presentation.id, in: .hud, .dismissed(.programmatic)), .invalidated])
}

@Test func swipeDismissesPastItsDistanceTowardItsEdgeAlone() {
    let rows: [(Overlay.Swipe, CGSize, LayoutDirection, Bool)] = [
        (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: 39), .leftToRight, false), (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: 40), .leftToRight, true),
        (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: -40), .leftToRight, false), (.init(toward: .leading, distance: 30), CGSize(width: -30, height: 0), .leftToRight, true),
        (.init(toward: .leading, distance: 30), CGSize(width: -30, height: 0), .rightToLeft, false), (.init(toward: [.top, .trailing], distance: 30), CGSize(width: 30, height: 0), .leftToRight, true)
    ]
    expectNoDifference(rows.map { swipe, translation, direction, _ in swipe.dismisses(at: translation, layoutDirection: direction) }, rows.map(\.3))
}
