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
        let (remaining, ended) = requests.partitioned { request in request.sheet === sheet }
        requests = remaining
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

@MainActor private func attachedController(clock: any Clock<Duration> = HeldClock.stopped, host: PanelHost = PanelHost(offscreen: desk)) -> OverlayController {
    let controller = OverlayController(clock: clock, host: host)
    controller.enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
    return controller
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.timeLimit(.minutes(1))) struct OverlayControllerTests {
    private let controller = attachedController()

    // --- [PRESENTATION]

    @Test static func independentPanelsNeedNoWindowAndRefuseWindowContent() async {
        let controller = OverlayController(clock: HeldClock.stopped, host: PanelHost(offscreen: desk), panelTheme: .system)
        defer { controller.invalidate() }
        let first = controller.present(.hud, animated: false) { Text("Volume") }
        #expect(await first.isPresented())
        let dialog = controller.present(.dialog, animated: false) { Text("Draft") }
        #expect(await dialog.ended() == .placementUnavailable)
        let second = controller.present(.hud, animated: false) { Text("Brightness") }
        #expect(await first.ended() == .replaced)
        #expect(await second.isPresented())
        controller.dismiss(animated: false)
        #expect(await second.ended() == .dismissed(.programmatic))
    }

    @Test static func aSheetOfAControllerThatComesBackOutlivesItsFirstMount() async throws {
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
        func ask() -> Task<Int?, Never> { Task.immediate { await first.ask("Keep the draft?", answers: [Overlay.PromptAction("Keep", value: 1)]) } }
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

    @Test func aNoticeKeepsItsOwnersTransitionIncludingAnExplicitAbsence() {
        defer { controller.invalidate() }
        var draws = 0
        let custom = Overlay(.toast) { overlay in
            overlay.transition = {
                draws += 1
                return IdentityTransition()
            }
        }
        let notice = Notice("Saved")
        let shown = controller.presentNotice(notice, overlay: custom, lifetime: .persistent, announces: false)
        let before = draws
        _ = shown.overlay.transition?()
        #expect(draws == before + 1)
        let quiet = controller.presentNotice(notice, overlay: Overlay(.toast) { $0.transition = nil }, lifetime: .persistent, announces: false)
        #expect(quiet.overlay.transition == nil)
        #expect(quiet.overlay.timeout == nil)
    }

    @Test(arguments: [42, nil] as [Int?]) func replyOrCancellationReleasesThePresentation(expected: Int?) async throws {
        var offered: Overlay.Reply<Int>?
        func content(_ reply: Overlay.Reply<Int>) -> Text {
            offered = reply
            return Text("Pick")
        }
        let question = Task.immediate { await controller.present(.dialog, content: content) }
        defer { question.cancel() }
        weak let presentation = controller.presentations(in: .dialog).first
        _ = try #require(presentation).content.view()
        try #require(offered?.presentation.phase.isLive == true)
        switch expected {
        case .some:
            let pending = offered.take()
            let reply = try #require(pending)
            reply(42)
        case nil:
            offered = nil
            question.cancel()
        }
        let answer = await withTaskCancellationHandler {
            await question.value
        } onCancel: {
            question.cancel()
        }
        #expect(answer == expected)
        #expect(presentation == nil)
        #expect(controller.presentations(in: .dialog).isEmpty)
    }

    @Test(arguments: [(true, 42), (false, nil)] as [(Bool, Int?)]) static func onlyTheFirstReplyCanOwnAQueuedDismissal(replyFirst: Bool, expected: Int?) async {
        let controller = OverlayController(clock: HeldClock.stopped, host: PanelHost(offscreen: desk))
        defer { controller.invalidate() }
        let draft = controller.present(.dialog) { Text("Draft") }
        let reply = Overlay.Reply<Int>(presentation: draft)
        controller.send(.reply(draft.id))
        #expect(draft.phase == .queued)
        let respond = {
            reply(42)
            reply(99)
        }
        let dismiss = { draft.dismiss(animated: false) }
        let attempts = replyFirst ? [respond, dismiss] : [dismiss, respond]
        let trigger = controller.present(.toast, onEnd: { _ in attempts.forEach { $0() } }, content: { EmptyView() })
        trigger.dismiss(animated: false)
        #expect(draft.phase == .finished(.dismissed(.programmatic)))
        #expect(await reply.value() == expected)
        #expect(await reply.value() == nil)
    }

    @Test(arguments: [(false, nil), (true, 2)] as [(Bool, Int?)]) func refusedAnswerIsForgotten(retries: Bool, expected: Int?) async throws {
        defer { controller.invalidate() }
        let permits = Atomic(false)
        let presentation = controller.present(Overlay(.dialog) { $0.shouldClose = { _ in permits.exchange(true, ordering: .relaxed) } }) { Text("Draft") }
        let events = controller.events()
        let reply = Overlay.Reply<Int>(presentation: presentation)
        reply(1)
        try #require(await events.contains(.answered(presentation.id, .programmatic, closes: false)))
        #expect(presentation.answer == nil)
        let close: () -> Void = retries ? { reply(2) } : { presentation.dismiss(animated: false) }
        close()
        #expect(await reply.value() == expected)
        #expect(presentation.phase == .finished(.dismissed(.programmatic)))
    }

    @Test func updatedContentKeepsItsPresentation() {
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

    @Test func readerOfOneQueueMissesTheOthers() {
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

    @Test(arguments: [(Overlay.Queue.Panels.shared, 1), (.separate(), 2)]) static func queueOpensAPanelForAllItsCardsOrForEach(_ panels: Overlay.Queue.Panels, count: Int) {
        var visible: [Bool] = []
        let host = PanelHost(offscreen: desk, present: { _, _ in visible.append(true) }, dismiss: { _ in visible.append(false) })
        let controller = attachedController(host: host)
        let notice = Overlay(.toast) { ($0.placement, $0.queue.panels) = (.panel(.hud, at: .screen(.top)), panels) }
        let shown = (0..<2).map { _ in controller.present(notice, animated: false) { Text("Saved") } }
        expectNoDifference(shown.map(\.phase.isLive), [true, true])
        controller.invalidate()
        expectNoDifference(visible, Array(repeating: true, count: count) + Array(repeating: false, count: count))
    }

    @Test func sharedPanelTakesClicksWhereItsCardsAre() {
        let notice = Overlay(.toast) { ($0.placement, $0.queue.panels) = (.panel(.hud, at: .screen(.top)), .shared) }
        let card = controller.present(notice, animated: false) { Text("Saved") }
        controller.place(card.id, at: CGRect(x: 0, y: 0, width: 100, height: 40))
        let (over, below) = (CGPoint(x: 50, y: 20), CGPoint(x: 50, y: 60))
        expectNoDifference([over, below].map { point in controller.hasCard(at: point, inPanel: card.id) }, [true, false])
        expectNoDifference(controller.hasCard(at: over), false)
    }

    @Test static func cardDrawnByItsReaderIsPresentedAndOpensNoPanel() async {
        let controller = attachedController(host: PanelHost(offscreen: desk, present: { _, _ in Issue.record("A panel opened") }))
        let presentation = controller.present(.peek, animated: false) { Text("Volume") }
        #expect(await presentation.isPresented())
        expectNoDifference(controller.cards, [])
    }

    @Test func openerHearsTheEndOnce() {
        var reasons: [Overlay.EndReason] = []
        let presentation = controller.present(.dialog, onEnd: { reason in reasons.append(reason) }, content: { Text("Draft") })
        presentation.dismiss(.escape)
        expectNoDifference(reasons, [.dismissed(.escape)])
    }

    @Test static func callbackThatAlwaysAsksAgainEndsItsTurn() {
        var next: Overlay.Presentation?
        weak var owner: OverlayController?
        let host = PanelHost(offscreen: desk, present: { _, _ in next = owner?.present(.hud) { Text("Again") } })
        let controller = attachedController(host: host)
        owner = controller
        controller.present(.hud) { Text("First") }
        #expect(next?.phase == .queued)
        controller.invalidate()
    }

    @Test static func presenterMayDismissWhileItPresents() {
        var calls: [String] = []
        weak var owner: OverlayController?
        let host = PanelHost(
            offscreen: desk,
            present: { _, _ in
                calls.append("present began")
                owner?.dismiss(in: .hud, animated: false)
                calls.append("present ended")
            }, dismiss: { _ in calls.append("dismiss") })
        let controller = attachedController(host: host)
        owner = controller
        let presentation = controller.present(.hud) { Text("Volume") }
        expectNoDifference(calls, ["present began", "present ended", "dismiss"])
        expectNoDifference(presentation.phase, .finished(.dismissed(.programmatic)))
    }

    @Test(arguments: [true, false]) static func theLastReaderReleasesTheTimeout(callerLast: Bool) {
        let clock = HeldClock.stopped
        let controller = attachedController(clock: clock)
        defer { controller.invalidate() }
        var endings: [Overlay.EndReason] = []
        let banner = Overlay(.banner) { $0.timeout = .seconds(4) }
        let card = controller.present(banner, animated: false, onEnd: { endings.append($0) }, content: { Text("Saved") })
        controller.send(.presented(card.id))
        clock.advance(by: .seconds(1))
        let (first, second) = (UUID(), UUID())
        card.holdReading(true)
        [first, first, second].forEach { card.holdReading(true, by: $0) }
        card.holdReading(false, by: first)
        let caller = { card.holdReading(false) }
        let reader = { card.holdReading(false, by: second) }
        let (release, finish) = callerLast ? (reader, caller) : (caller, reader)
        release()
        clock.advance(by: .seconds(10))
        controller.send(.wake)
        #expect(card.phase == .presented)
        finish()
        clock.advance(by: .seconds(3))
        controller.send(.wake)
        #expect(endings == [.timedOut])
    }

    @Test static func nearerDeadlineMovesTheAlarm() async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        var waits = pauses.makeAsyncIterator()
        let controller = attachedController(clock: HeldClock(pause: pause))
        defer { controller.invalidate() }
        func show(for timeout: Duration) -> Overlay.Presentation { controller.present(Overlay(.hud) { ($0.queue.capacity, $0.timeout) = (2, timeout) }) { Text("Volume") } }
        let later = show(for: .seconds(10))
        let first = try await waits.requireNext()
        #expect(first.input == later.overlay.timeout)
        let sooner = show(for: .seconds(1))
        let next = try await waits.requireNext()
        #expect(next.input == sooner.overlay.timeout)
        next.answer()
        #expect(await sooner.ended() == .timedOut)
        #expect(later.phase == .presented)
    }

    @Test func answerIsLostWhereTheCardIsTakenBeforeItMayClose() async throws {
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

    @Test static func requestTakenBackBeforeItsTurnWasNeverPresented() async {
        let controller = OverlayController(host: PanelHost(offscreen: desk))
        let presentation = controller.present(.dialog) { Text("Pick") }
        presentation.dismiss()
        #expect(!(await presentation.isPresented()))
    }

    @Test func contentOfAnotherControllerOwnsNothingHere() {
        let outer = attachedController()
        let presentation = controller.present(.toast, from: outer.present(.dialog) { Text("Pick") }) { Text("Saved") }
        expectNoDifference(presentation.phase.isLive, true)
    }

    @Test static func releasedControllerEndsEveryCardOnceItsOwnerIsDone() async {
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

    @Test func cardKnowsHowManyStandInFrontOfIt() {
        let shown = (0..<3).map { _ in controller.present(.toast) { Text("Saved") } }
        expectNoDifference(shown.map(\.depth), [2, 1, 0])
        shown[1].dismiss()
        expectNoDifference(shown.map(\.depth), [1, 1, 0])
    }

    // --- [EVENTS]

    @Test func droppedHoldFreesItsQueue() async {
        defer { controller.invalidate() }
        let events = controller.events()
        let reservation = controller.reserve(.toast, priority: 1).reservation
        #expect(await events.contains(.released(reservation)))
    }

    @Test static func eventsNameEachStepOnce() async {
        var visible: [Bool] = []
        let host = PanelHost(offscreen: desk, present: { _, _ in visible.append(true) }, dismiss: { _ in visible.append(false) })
        let controller = OverlayController(host: host)
        let events = controller.events()
        controller.enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
        let presentation = controller.present(.hud) { Text("Volume") }
        presentation.dismiss(animated: false)
        expectNoDifference(visible, [true, false])
        expectNoDifference(presentation.phase, .finished(.dismissed(.programmatic)))
        controller.invalidate()
        let received = await Array(events)
        expectNoDifference(received, [.attached, .presented(presentation.id, in: .hud), .finished(presentation.id, in: .hud, .dismissed(.programmatic)), .invalidated])
    }

    @Test func unreadEventsKeepTheNewestAlone() async throws {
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
            (.init(toward: .leading, distance: 30), CGSize(width: -30, height: 0), .rightToLeft, false),
            (.init(toward: [.top, .trailing], distance: 30), CGSize(width: 30, height: 0), .leftToRight, true),
            (.init(toward: .bottom, distance: 40), CGSize(width: 60, height: 50), .leftToRight, false),
            (.init(toward: [.top, .trailing], distance: 30), CGSize(width: 30, height: -30), .leftToRight, true)
        ] as [(Overlay.Swipe, CGSize, LayoutDirection, Bool)]) nonisolated static func swipeDismissesPastItsDistanceTowardItsEdgeAlone(
            swipe: Overlay.Swipe, translation: CGSize, direction: LayoutDirection, dismisses: Bool
        )
    { #expect(swipe.dismisses(at: translation, layoutDirection: direction) == dismisses) }

    @Test(
        arguments: [
            (.bottom, CGVector(dx: 9, dy: 1), .vertical), (.leading, CGVector(dx: 1, dy: 9), .horizontal), ([.trailing, .bottom], CGVector(dx: 9, dy: 1), .horizontal),
            ([.trailing, .bottom], CGVector(dx: 1, dy: 9), .vertical)
        ] as [(Edge.Set, CGVector, Axis)]) nonisolated static func aWheelSwipeFollowsTheWayItSetsOffAmongTheEdgesOffered(edges: Edge.Set, delta: CGVector, axis: Axis)
    { #expect(Overlay.Swipe(toward: edges).axis(along: delta) == axis) }

    @Test(
        arguments: [
            (40, [(30, .began, 1_000), (0, .ended, 1_050), (25, .began, 5_000), (14, .changed, 5_020), (1, .changed, 5_040)], [30, nil, 25, 39, nil], [true, true, true, true, true], true),
            (60, [(20, .began, 1_000), (40, [], 1_020), (35, .changed, 1_040)], [20, 20, 55], [true, false, true], false)
        ] as [(CGFloat, [(CGFloat, NSEvent.Phase, Int)], [CGFloat?], [Bool], Bool)]) nonisolated static func onlyOneContinuousScrollCanDismiss(
            distance: CGFloat, scrolls: [(CGFloat, NSEvent.Phase, Int)], positions: [CGFloat?], consumed: [Bool], dismisses: Bool
        )
    {
        let swipe = Overlay.Swipe(toward: .bottom, distance: distance)
        let steps = scrolls.reductions((wheel: WheelSequence<CGFloat>.idle, dismisses: false, isConsumed: false)) { step, scroll in
            let sample = WheelSample(delta: scroll.0, isPrecise: true, phase: scroll.1, timestamp: .milliseconds(scroll.2))
            return swipe.receiving(sample, along: .vertical, after: step.wheel, layoutDirection: .leftToRight)
        }.dropFirst()
        expectNoDifference(steps.map(\.wheel.pendingPosition), positions)
        expectNoDifference(steps.map(\.isConsumed), consumed)
        expectNoDifference(steps.map(\.dismisses), Array(repeating: false, count: scrolls.count - 1) + [dismisses])
    }

    // --- [PLACEMENT]

    @Test(arguments: [(UnitPoint.bottom, [30, 20, 0]), (.top, [0, 10, 0])] as [(UnitPoint, [CGFloat])]) nonisolated static func foldedCollapsedStackStaysWithinItsEdge(
        _ placement: UnitPoint, tops: [CGFloat]
    ) {
        let sizes = [40, 40, 70].map { CGSize(width: 100, height: $0) }
        let arranged = Overlay.CollapsedStack(peek: 10).arranged(sizes, at: placement)
        expectNoDifference(arranged.frames.map(\.minY), tops)
        expectNoDifference(arranged.size, sizes[2])
    }

    @Test(arguments: [(UnitPoint.bottom, CGFloat(380)), (.top, 600), (.bottomTrailing, 600)]) nonisolated static func cardsRestAboveTheBarsTheyWouldCover(_ placement: UnitPoint, floor: CGFloat) {
        let bars = [CGRect(x: 100, y: 390, width: 200, height: 90), CGRect(x: 100, y: 500, width: 200, height: 80)].map { OverlayBar(frame: $0, edges: .bottom) }
        let room = bars.room(for: CGSize(width: 100, height: 60), in: CGRect(x: 0, y: 0, width: 600, height: 600), at: placement, gap: 10)
        expectNoDifference(room, CGRect(x: 0, y: 0, width: 600, height: floor))
    }
}
