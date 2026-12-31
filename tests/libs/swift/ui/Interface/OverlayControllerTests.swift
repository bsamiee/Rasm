internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import Observation
internal import SwiftUI
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let desk = WindowState(screenVisibleFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800))

private final class SheetWindow: NSWindow {
    private var requests: [(sheet: NSWindow, answer: ((NSApplication.ModalResponse) -> Void)?)] = []

    override var sheets: [NSWindow] { requests.map(\.sheet) }

    override func beginSheet(_ sheet: NSWindow, completionHandler answer: ((NSApplication.ModalResponse) -> Void)? = nil) { requests.append((sheet, answer)) }

    override func endSheet(_ sheet: NSWindow, returnCode: NSApplication.ModalResponse) {
        let ended = requests.filter { request in request.sheet === sheet }
        requests.removeAll { request in request.sheet === sheet }
        ended.forEach { request in request.answer?(returnCode) }
    }
}

@MainActor @Observable private final class ShownController {
    var controller: OverlayController

    init(_ controller: OverlayController) { self.controller = controller }
}

private struct SwappedRoot: View {
    let shown: ShownController

    var body: some View { WindowRoot(overlays: shown.controller) { Color.clear } }
}

@MainActor private func attachedController(clock: any Clock<Duration> = ContinuousClock(), host: PanelHost = PanelHost(offscreen: desk)) -> OverlayController {
    let controller = OverlayController(clock: clock, host: host)
    controller.enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
    return controller
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PRESENTATION]

@MainActor @Test(.timeLimit(.minutes(1))) func aSheetOfAControllerThatComesBackOutlivesItsFirstMount() async throws {
    let (first, second) = (OverlayController(), OverlayController())
    let shown = ShownController(first)
    let window = SheetWindow(contentRect: CGRect(x: -100_000, y: -100_000, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: SwappedRoot(shown: shown))
    window.orderBack(nil)
    defer { window.close() }
    func isMounted(_ next: OverlayController) async -> Bool {
        shown.controller = next
        window.layoutIfNeeded()
        return await Observations { next.isAttached }.contains(true)
    }
    func ask() -> Task<Int?, Never> { Task.immediate { await first.ask("Keep the draft?", answers: [Overlay.Answer("Keep", value: 1)]) } }
    try #require(await isMounted(first))
    let abandoned = ask()
    expectNoDifference(window.sheets.count, 1)
    try #require(await isMounted(second))
    #expect(!first.isAttached)
    try #require(await isMounted(first))
    let kept = ask()
    let forgotten = await abandoned.value
    expectNoDifference(forgotten, nil)
    let sheet = try #require(window.sheets.first)
    expectNoDifference(window.sheets.count, 1)
    window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
    let answer = await kept.value
    expectNoDifference(answer, 1)
    try #require(await isMounted(second))
    first.invalidate()
    let late = await ask().value
    expectNoDifference(late, nil)
}

@MainActor @Test(.timeLimit(.minutes(1))) func presentedContentAnswersItsCaller() async throws {
    let controller = attachedController()
    var offered: Overlay.Reply<Int>?
    func content(_ reply: Overlay.Reply<Int>) -> Text {
        offered = reply
        return Text("Pick")
    }
    let question = Task.immediate { await controller.present(.dialog, content: content) }
    defer { question.cancel() }
    weak let presentation = controller.presentations(in: .dialog).first
    _ = try #require(presentation).content.view()
    try #require(offered != nil)
    offered.take()?(42)
    let answer = await withTaskCancellationHandler {
        await question.value
    } onCancel: {
        question.cancel()
    }
    #expect(answer == 42)
    #expect(presentation == nil)
    #expect(controller.presentations(in: .dialog).isEmpty)
}

@MainActor @Test(.timeLimit(.minutes(1))) func refusedAnswerIsForgotten() async throws {
    let controller = attachedController()
    defer { controller.invalidate() }
    let permits = Atomic(false)
    let presentation = controller.present(Overlay(.dialog) { $0.shouldClose = { _ in permits.exchange(true, ordering: .relaxed) } }) { Text("Draft") }
    let events = controller.events()
    let reply = Overlay.Reply<Int>(presentation: presentation)
    reply(1)
    try #require(await events.contains(.answered(presentation.id, .programmatic, closes: false)))
    presentation.dismiss(animated: false)
    #expect(await reply.value() == nil)
    #expect(presentation.phase == .finished(.dismissed(.programmatic)))
}

@MainActor @Test(.timeLimit(.minutes(1))) func cancelledCallerTakesItsOverlayAway() async throws {
    let controller = attachedController()
    defer { controller.invalidate() }
    var wasOffered = false
    func content(_ reply: Overlay.Reply<Int>) -> Text {
        wasOffered = reply.presentation.phase.isLive
        return Text("Pick")
    }
    let question = Task.immediate { await controller.present(.dialog, content: content) }
    defer { question.cancel() }
    weak let presentation = controller.presentations(in: .dialog).first
    _ = try #require(presentation).content.view()
    #expect(wasOffered)
    question.cancel()
    try #require(await Observations { controller.presentations(in: .dialog).isEmpty }.contains(true))
    #expect(await question.value == nil)
    #expect(presentation == nil)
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
    var visible: [Bool] = []
    let host = PanelHost(offscreen: desk, present: { _, _ in visible.append(true) }, dismiss: { _ in visible.append(false) })
    let controller = attachedController(host: host)
    let presentation = controller.present(.hud) { Text("Volume") }
    presentation.dismiss(animated: false)
    expectNoDifference(visible, [true, false])
    expectNoDifference(presentation.phase, .finished(.dismissed(.programmatic)))
}

@MainActor @Test(arguments: [(Overlay.Lane.Panels.shared, 1), (.separate(), 2)]) func laneOpensAPanelForAllItsCardsOrForEach(_ panels: Overlay.Lane.Panels, count: Int) {
    var visible: [Bool] = []
    let host = PanelHost(offscreen: desk, present: { _, _ in visible.append(true) }, dismiss: { _ in visible.append(false) })
    let controller = attachedController(host: host)
    let notice = Overlay(.toast) { ($0.placement, $0.lane.panels) = (.panel(.hud, at: .screen(.top)), panels) }
    let shown = (0..<2).map { _ in controller.present(notice, animated: false) { Text("Saved") } }
    expectNoDifference(shown.map(\.phase.isLive), [true, true])
    controller.invalidate()
    expectNoDifference(visible, Array(repeating: true, count: count) + Array(repeating: false, count: count))
}

@MainActor @Test func sharedPanelTakesClicksWhereItsCardsAre() {
    let controller = attachedController()
    let notice = Overlay(.toast) { ($0.placement, $0.lane.panels) = (.panel(.hud, at: .screen(.top)), .shared) }
    let card = controller.present(notice, animated: false) { Text("Saved") }
    controller.place(card.id, at: CGRect(x: 0, y: 0, width: 100, height: 40))
    let (over, below) = (CGPoint(x: 50, y: 20), CGPoint(x: 50, y: 60))
    expectNoDifference([over, below].map { point in controller.hasCard(at: point, inPanel: card.id) }, [true, false])
    expectNoDifference(controller.hasCard(at: over), false)
}

@MainActor @Test(.timeLimit(.minutes(1))) func cardDrawnByItsReaderIsPresentedAndOpensNoPanel() async {
    let controller = attachedController(host: PanelHost(offscreen: desk, present: { _, _ in Issue.record("A panel opened") }))
    let presentation = controller.present(.peek, animated: false) { Text("Volume") }
    let isPresented = await presentation.isPresented()
    expectNoDifference(isPresented, true)
    expectNoDifference(controller.cards, [])
}

@MainActor @Test func openerHearsTheEndOnce() {
    let controller = attachedController()
    var reasons: [Overlay.EndReason] = []
    let presentation = controller.present(.dialog, onEnd: { reason in reasons.append(reason) }, content: { Text("Draft") })
    presentation.dismiss(.escape)
    expectNoDifference(reasons, [.dismissed(.escape)])
}

@MainActor @Test func callbackThatAlwaysAsksAgainEndsItsTurn() {
    var next: Overlay.Presentation?
    var controller: OverlayController?
    defer { controller = nil }
    let host = PanelHost(offscreen: desk, present: { _, _ in next = controller?.present(.hud) { Text("Again") } })
    controller = attachedController(host: host)
    controller?.present(.hud) { Text("First") }
    #expect(next?.phase == .queued)
    controller?.invalidate()
}

@MainActor @Test func presenterMayDismissWhileItPresents() {
    var calls: [String] = []
    var controller: OverlayController?
    defer { controller = nil }
    let host = PanelHost(
        offscreen: desk,
        present: { _, _ in
            calls.append("present began")
            controller?.dismiss(in: .hud, animated: false)
            calls.append("present ended")
        }, dismiss: { _ in calls.append("dismiss") })
    controller = attachedController(host: host)
    let presentation = controller?.present(.hud) { Text("Volume") }
    expectNoDifference(calls, ["present began", "present ended", "dismiss"])
    expectNoDifference(presentation?.phase, .finished(.dismissed(.programmatic)))
}

@MainActor @Test(.timeLimit(.minutes(1))) func nearerDeadlineMovesTheAlarm() async throws {
    let (pauses, pause) = Call<Duration, Void>.held()
    var waits = pauses.makeAsyncIterator()
    let controller = attachedController(clock: HeldClock(pause: pause))
    defer { controller.invalidate() }
    func show(for timeout: Duration) -> Overlay.Presentation { controller.present(Overlay(.hud) { ($0.lane.capacity, $0.timeout) = (2, timeout) }) { Text("Volume") } }
    let later = show(for: .seconds(10))
    let first = try #require(await waits.next())
    #expect(first.input == later.overlay.timeout)
    let sooner = show(for: .seconds(1))
    let next = try #require(await waits.next())
    #expect(next.input == sooner.overlay.timeout)
    next.answer()
    #expect(await sooner.ended() == .timedOut)
    #expect(later.phase == .presented)
}

@MainActor @Test(.timeLimit(.minutes(1))) func answerIsLostWhereTheCardIsTakenBeforeItMayClose() async throws {
    let controller = attachedController()
    let entered = Deferred<DismissReason, Never>()
    let cancelled = Deferred<Void, Never>()
    let draft = Overlay(.dialog) { overlay in
        overlay.shouldClose = { reason in
            entered.resolve(reason)
            do { try await Task.waitForCancellation() } catch {
                cancelled.resolve()
                return false
            }
        }
    }
    let presentation = controller.present(draft) { Text("Draft") }
    let reply = Overlay.Reply<Int>(presentation: presentation)
    reply(1)
    #expect(try await entered.value() == .programmatic)
    expectNoDifference(presentation.phase, .confirmingClose(.programmatic))
    controller.invalidate()
    try await cancelled.value()
    #expect(presentation.phase == .finished(.invalidated))
    #expect(await reply.value() == nil)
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
        let again = controller?.present(.toast, onEnd: open) { Text("Again") }
        again?.dismiss(animated: false)
        let saved = controller?.present(.toast) { Text("Saved") }
        opened += [again, saved].compactMap(\.self)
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

// --- [EVENTS]

@MainActor @Test(.timeLimit(.minutes(1))) func droppedHoldFreesItsLane() async {
    let controller = attachedController()
    defer { controller.invalidate() }
    let events = controller.events()
    let reservation = controller.reserve(.toast, priority: 1).reservation
    let isReleased = await events.contains(.released(reservation))
    #expect(isReleased)
}

@MainActor @Test(.timeLimit(.minutes(1))) func eventsNameEachStepOnce() async {
    let controller = OverlayController(host: PanelHost(offscreen: desk))
    let events = controller.events()
    controller.enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
    let presentation = controller.present(.hud) { Text("Volume") }
    presentation.dismiss(animated: false)
    controller.invalidate()
    let received = await Array(events)
    expectNoDifference(received, [.attached, .presented(presentation.id, in: .hud), .finished(presentation.id, in: .hud, .dismissed(.programmatic)), .invalidated])
}

@MainActor @Test(.timeLimit(.minutes(1))) func unreadEventsKeepTheNewestAlone() async throws {
    let controller = attachedController()
    let events = controller.events(bufferingNewest: 2)
    let reservations = (0..<5).map { _ in controller.reserve(.toast).reservation }
    controller.invalidate()
    let kept = await Array(events)
    expectNoDifference(kept, [.reserved(try #require(reservations.last)), .invalidated])
}

// --- [SWIPES]

@Test(
    arguments: [
        (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: 39), .leftToRight, false), (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: 40), .leftToRight, true),
        (.init(toward: .bottom, distance: 40), CGSize(width: 0, height: -40), .leftToRight, false), (.init(toward: .leading, distance: 30), CGSize(width: -30, height: 0), .leftToRight, true),
        (.init(toward: .leading, distance: 30), CGSize(width: -30, height: 0), .rightToLeft, false), (.init(toward: [.top, .trailing], distance: 30), CGSize(width: 30, height: 0), .leftToRight, true),
        (.init(toward: .bottom, distance: 40), CGSize(width: 60, height: 50), .leftToRight, false), (.init(toward: [.top, .trailing], distance: 30), CGSize(width: 30, height: -30), .leftToRight, true)
    ] as [(Overlay.Swipe, CGSize, LayoutDirection, Bool)]) func swipeDismissesPastItsDistanceTowardItsEdgeAlone(swipe: Overlay.Swipe, translation: CGSize, direction: LayoutDirection, dismisses: Bool)
{ #expect(swipe.dismisses(at: translation, layoutDirection: direction) == dismisses) }

@Test(
    arguments: [
        (.bottom, CGVector(dx: 9, dy: 1), .vertical), (.leading, CGVector(dx: 1, dy: 9), .horizontal), ([.trailing, .bottom], CGVector(dx: 9, dy: 1), .horizontal),
        ([.trailing, .bottom], CGVector(dx: 1, dy: 9), .vertical)
    ] as [(Edge.Set, CGVector, Axis)]) func aWheelSwipeFollowsTheWayItSetsOffAmongTheEdgesOffered(edges: Edge.Set, delta: CGVector, axis: Axis)
{ #expect(Overlay.Swipe(toward: edges).axis(along: delta) == axis) }

@Test func shortScrollsDoNotAddUp() {
    let swipe = Overlay.Swipe(toward: .bottom, distance: 40)
    let steps: [(delta: CGFloat, phase: NSEvent.Phase, milliseconds: Int)] = [(30, .began, 1_000), (0, .ended, 1_050), (25, .began, 5_000), (14, .changed, 5_020), (1, .changed, 5_040)]
    let samples = steps.map { step in WheelSample(delta: step.delta, isPrecise: true, phase: step.phase, timestamp: .milliseconds(step.milliseconds)) }
    let dismissals = samples.reductions((wheel: WheelSequence<CGFloat>.idle, dismisses: false, isConsumed: false)) { step, sample in
        swipe.receiving(sample, along: .vertical, after: step.wheel, layoutDirection: .leftToRight)
    }.dropFirst().map(\.dismisses)
    expectNoDifference(dismissals, [false, false, false, false, true])
}

@Test func aScrollOfAnotherWheelLeavesASwipeWhereItIs() {
    let swipe = Overlay.Swipe(toward: .bottom, distance: 60)
    let scrolls: [(delta: CGFloat, phase: NSEvent.Phase, milliseconds: Int)] = [(20, .began, 1_000), (40, [], 1_020), (35, .changed, 1_040)]
    let samples = scrolls.map { scroll in WheelSample(delta: scroll.delta, isPrecise: true, phase: scroll.phase, timestamp: .milliseconds(scroll.milliseconds)) }
    let steps = samples.reductions((wheel: WheelSequence<CGFloat>.idle, dismisses: false, isConsumed: false)) { step, sample in
        swipe.receiving(sample, along: .vertical, after: step.wheel, layoutDirection: .leftToRight)
    }.dropFirst()
    expectNoDifference(steps.map(\.wheel.pendingPosition), [20, 20, 55])
    expectNoDifference(steps.map(\.isConsumed), [true, false, true])
}

// --- [PLACEMENT]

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
