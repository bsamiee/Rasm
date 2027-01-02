internal import Foundation
internal import IdentifiedCollections
internal import PropertyBased
internal import SwiftUI
internal import Tagged
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let visible = OverlaySchedule.Host(isAttached: true, exposure: .visible(acceptsInput: true, activity: .active))

private final class Stage {
    var schedule = OverlaySchedule()
    var time = Duration.zero
    var ended: [(id: Overlay.Presentation.ID, reason: Overlay.EndReason)] = []

    init() { send(.host(visible)) }

    @discardableResult func send(_ input: OverlaySchedule.Input) -> [OverlaySchedule.Effect] {
        let effects = schedule.receive(input, at: time)
        ended += effects.compactMap { effect in
            switch effect {
            case .publish(.finished(let id, _, let reason)): (id, reason)
            case .confirmClose, .announce, .announceEscape, .publish: nil
            }
        }
        return effects
    }

    func show(_ overlay: Overlay, replacing previous: Overlay.Presentation.ID? = nil, parent: Overlay.Presentation.ID? = nil, animated: Bool = true) -> Overlay.Presentation.ID {
        let request = OverlaySchedule.Request(overlay, replaces: previous, parent: parent, animated: animated)
        send(.submit(request))
        send(.presented(request.id))
        return request.id
    }

    func advance(by duration: Duration, sourceLocation: SourceLocation = #Testing::sourceLocation) {
        let target = time + duration
        sequence(state: ()) { _ in self.schedule.deadline }.lazy.prefix(while: { self.time < $0 && $0 <= target }).forEach { deadline in
            time = deadline
            send(.wake)
        }
        time = target
        #expect(schedule.deadline.map { $0 > time } != false, sourceLocation: sourceLocation)
    }

    func phase(_ id: Overlay.Presentation.ID) -> Overlay.Phase? {
        schedule.entries[id: id]?.phase ?? schedule.waiting[id: id].map { _ in .queued } ?? ended.last { $0.id == id }.map { .finished($0.reason) }
    }

    func phases(_ ids: Overlay.Presentation.ID...) -> [Overlay.Phase?] { ids.map(phase) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct OverlayScheduleTests {
    private let stage = Stage()

    // --- [ADMISSION]

    @Test func replacementEndsWhenItsTargetIsGone() {
        let missing = Overlay.Presentation.ID()
        let late = stage.show(.toast, replacing: missing)
        let lenient = stage.show(Overlay(.toast) { $0.requiresReplaced = false }, replacing: missing)
        #expect(stage.phases(late, lenient) == [.finished(.replacementUnavailable), .presented])
    }

    @Test func nextDialogWaitsUntilTheLastOneLeftTheScreen() {
        let (first, second) = (stage.show(.dialog), stage.show(.dialog))
        stage.send(.dismiss(first, .programmatic, animated: true))
        #expect(stage.phases(first, second) == [.dismissing(.dismissed(.programmatic)), .queued])
        stage.send(.removed(first))
        #expect(stage.phases(first, second) == [.finished(.dismissed(.programmatic)), .presenting])
    }

    @Test func waitingRequestsComeInTheirOrderAndAnUpdateKeepsItsPlace() {
        let ids = (0..<3).map { _ in stage.show(.dialog) }
        let update = stage.show(.dialog, replacing: ids[1])
        stage.send(.withdraw(ids[0], animated: true))
        stage.send(.removed(ids[0]))
        #expect(stage.phases(ids[1], update, ids[2]) == [.finished(.replaced), .presenting, .queued])
    }

    @Test(arguments: [(true, Overlay.Phase.finished(.replacementUnavailable)), (false, .presenting)]) func updateOnItsWayOutlivesItsTargetWhereItMay(_ requiresReplaced: Bool, late: Overlay.Phase) {
        let shown = stage.show(.toast)
        let update = stage.show(Overlay(.toast) { ($0.delay, $0.requiresReplaced) = (.seconds(1), requiresReplaced) }, replacing: shown)
        stage.send(.dismissUnlessReplaced(shown))
        #expect(stage.phases(shown, update) == [.presented, .queued])
        stage.send(.dismiss(shown, .programmatic, animated: true))
        stage.advance(by: .seconds(1))
        stage.send(.dismissUnlessReplaced(shown))
        #expect(stage.phases(shown, update) == [.dismissing(.dismissed(.programmatic)), late])
    }

    @Test(arguments: [(Overlay.ReplacementTransition.crossfade, true, true), (.cut, true, false), (.ownTransitions, false, false)]) func replacementStatesHowBothCardsChangeOver(
        _ replacementTransition: Overlay.ReplacementTransition, animated: Bool, expected: Bool
    ) {
        let shown = stage.show(.toast)
        let next = stage.show(Overlay(.toast) { $0.replacementTransition = replacementTransition }, replacing: shown, animated: animated)
        let entries = [shown, next].map { stage.schedule.entries[id: $0] }
        #expect(entries.map { $0?.replacementTransition } == [replacementTransition, replacementTransition])
        #expect(entries.map { $0?.isAnimated } == [expected, expected])
    }

    @Test(arguments: [true, false]) func cardsAdmittedTogetherKeepTheirOwnAnimation(first: Bool) {
        stage.send(.host(.init()))
        let requests = [first, !first].map { OverlaySchedule.Request(.banner, animated: $0) }
        requests.forEach { stage.send(.submit($0)) }
        stage.send(.host(visible))
        #expect(requests.map { stage.schedule.entries[id: $0.id]?.isAnimated } == [first, !first])
    }

    @Test func newestFloatingPanelTakesTheFreePlace() {
        let queue = Overlay.Queue(id: "stack", capacity: 2, order: .lifo)
        let ids = (0..<4).map { _ in stage.show(Overlay(queue: queue)) }
        stage.send(.dismiss(ids[0], .programmatic, animated: true))
        let remaining = ids.dropFirst().map(stage.phase)
        let expected: [Overlay.Phase?] = [.presented, .queued, .presenting]
        #expect(remaining == expected)
    }

    @Test(arguments: [(Overlay.Queue.Arrival.waits, Overlay.Phase.presented, Overlay.Phase.queued), (.replacesWeaker, .finished(.replaced), .presenting), (.postponesWeaker, .queued, .presenting)])
    func strongerRequestTakesAFullQueue(_ arrival: Overlay.Queue.Arrival, weak: Overlay.Phase, strong: Overlay.Phase) {
        let queue = Overlay.Queue(id: "claims", arrival: arrival)
        let low = stage.show(Overlay(queue: queue, priority: 1))
        let high = Overlay.Presentation.ID()
        stage.send(.submit(.init(id: high, Overlay(queue: queue, priority: 2))))
        stage.send(.removed(low))
        #expect(stage.phases(low, high) == [weak, strong])
    }

    @Test func postponedNoticeReturnsWithTheTimeItHadLeft() {
        let queue = Overlay.Queue(id: "claims", arrival: .postponesWeaker)
        let low = stage.show(Overlay(queue: queue, priority: 1, timeout: .seconds(4)))
        stage.advance(by: .seconds(3))
        let high = stage.show(Overlay(queue: queue, priority: 2))
        stage.send(.removed(low))
        stage.advance(by: .seconds(10))
        stage.send(.dismiss(high, .programmatic, animated: true))
        stage.send(.presented(low))
        stage.advance(by: .milliseconds(999))
        #expect(stage.phase(low) == .presented)
        stage.advance(by: .milliseconds(1))
        #expect(stage.phase(low) == .dismissing(.timedOut))
    }

    @Test func noticeWaitsForItsReaderWhereItsTimeIsAutomaticAlone() {
        let automatic = stage.show(Overlay(queue: .init(id: "automatic"), timeout: .seconds(4), pausesTimeoutFor: [.voiceOver, .switchControl]))
        let stated = stage.show(Overlay(queue: .init(id: "stated"), timeout: .seconds(4)))
        stage.send(.automaticTimeoutHeld(automatic, false))
        stage.advance(by: .seconds(1))
        stage.send(.automaticTimeoutHeld(automatic, true))
        stage.advance(by: .seconds(3))
        #expect(stage.phase(stated) == .dismissing(.timedOut))
        stage.send(.removed(stated))
        stage.advance(by: .seconds(7))
        #expect(stage.phase(automatic) == .presented)
        stage.send(.automaticTimeoutHeld(automatic, false))
        stage.advance(by: .milliseconds(2_999))
        #expect(stage.phase(automatic) == .presented)
        stage.advance(by: .milliseconds(1))
        #expect(stage.phase(automatic) == .dismissing(.timedOut))
    }

    @Test func renewedMessageStaysItsWholeTimeFromThen() {
        let volume = stage.show(Overlay(queue: .hud, timeout: .seconds(3)))
        stage.advance(by: .seconds(2))
        stage.send(.renewed(volume))
        stage.advance(by: .seconds(2))
        #expect(stage.phase(volume) == .presented)
        stage.advance(by: .seconds(1))
        #expect(stage.phase(volume) == .dismissing(.timedOut))
    }

    @Test(arguments: [false, true]) func messageRenewedBehindAStrongerOneReturnsWithItsWholeTime(leftTheScreen: Bool) {
        let queue = Overlay.Queue(id: "levels", arrival: .postponesWeaker)
        let volume = stage.show(Overlay(queue: queue, timeout: .seconds(3)))
        stage.advance(by: .seconds(2))
        let urgent = stage.show(Overlay(queue: queue, priority: 1))
        let steps = [OverlaySchedule.Input.removed(volume), .renewed(volume)]
        (leftTheScreen ? steps : steps.reversed()).forEach { stage.send($0) }
        stage.send(.dismiss(urgent, .programmatic, animated: true))
        stage.send(.removed(urgent))
        stage.send(.presented(volume))
        stage.advance(by: .seconds(2))
        #expect(stage.phase(volume) == .presented)
        stage.advance(by: .seconds(1))
        #expect(stage.phase(volume) == .dismissing(.timedOut))
    }

    @Test func postponedReplacementReturnsAfterItsTargetIsGone() {
        let queue = Overlay.Queue(id: "claims", arrival: .postponesWeaker)
        let first = stage.show(Overlay(queue: queue))
        let update = stage.show(Overlay(queue: queue), replacing: first)
        stage.send(.removed(first))
        let urgent = stage.show(Overlay(queue: queue, priority: 1))
        stage.send(.removed(update))
        stage.send(.dismiss(urgent, .programmatic, animated: true))
        #expect(stage.phase(update) == .presenting)
    }

    @Test func reservationClearsItsQueueAndHoldsItUntilReleased() {
        let shown = stage.show(.toast)
        let reservation = Overlay.Reservation(queue: .toast, priority: 1)
        stage.send(.reserve(reservation))
        let (waiting, equal, other) = (stage.show(.toast), stage.show(Overlay(.toast) { $0.priority = 1 }), stage.show(.banner))
        #expect(stage.phases(shown, waiting, equal, other) == [.dismissing(.replaced), .queued, .presented, .presented])
        stage.send(.release(reservation.id))
        #expect(stage.phase(waiting) == .presenting)
    }

    @Test func freedPlaceStaysEmptyForTheRefillDelay() {
        let queue = Overlay.Queue(id: "paced", refillDelay: .milliseconds(250))
        let (first, second) = (stage.show(Overlay(queue: queue)), stage.show(Overlay(queue: queue)))
        stage.send(.dismiss(first, .programmatic, animated: true))
        stage.advance(by: .milliseconds(249))
        #expect(stage.phase(second) == .queued)
        stage.advance(by: .milliseconds(1))
        #expect(stage.phase(second) == .presenting)
    }

    @Test func cardsOfAPacedQueueComeOneByOneWhileSomebodyCanSeeThem() {
        stage.send(.host(.init()))
        let queue = Overlay.Queue(id: "paced", capacity: 2, refillDelay: .milliseconds(250))
        let ids = (0..<2).map { _ in stage.show(Overlay(queue: queue)) }
        stage.send(.host(visible))
        stage.advance(by: .milliseconds(100))
        stage.send(.host(.init(isAttached: true, exposure: visible.exposure, isSuspended: true)))
        stage.advance(by: .seconds(60))
        stage.send(.host(visible))
        stage.advance(by: .milliseconds(149))
        #expect(ids.map(stage.phase) == [.presenting, .queued])
        stage.advance(by: .milliseconds(1))
        #expect(ids.map(stage.phase) == [.presenting, .presenting])
    }

    @Test func laterRequestOfOneKeyReplacesTheWaitingOne() {
        let search = Overlay(.toast) { $0.debounce = .init(for: .milliseconds(200), key: "search") }
        let save = stage.show(Overlay(.toast) { ($0.debounce, $0.delay) = (.init(for: .milliseconds(200), key: "save"), .seconds(1)) })
        let first = stage.show(search)
        stage.advance(by: .milliseconds(150))
        let second = stage.show(search)
        stage.advance(by: .milliseconds(199))
        #expect(stage.phases(first, second, save) == [.finished(.replaced), .queued, .queued])
        stage.advance(by: .milliseconds(1))
        #expect(stage.phases(second, save) == [.presenting, .queued])
    }

    // --- [LIMITS]

    @Test func fullWaitingListDropsWhatWouldComeLast() {
        stage.send(.host(.init()))
        let queue = Overlay.Queue(id: "short", waitingLimit: 2)
        let ids = [1, 3, 2].map { stage.show(Overlay(queue: queue, priority: $0)) }
        #expect(ids.map(stage.phase) == [.finished(.overflowed), .queued, .queued])
    }

    @Test func queueOfNoCapacityHoldsItsRequestsUntilItIsRaised() {
        let shown = stage.show(.toast)
        stage.send(.configure(Overlay.Queue(id: Overlay.Queue.toast.id, capacity: 0)))
        let held = stage.show(.toast)
        #expect(stage.phase(shown) == .presented)
        stage.send(.dismiss(shown, .programmatic, animated: true))
        #expect(stage.phase(held) == .queued)
        stage.send(.configure(Overlay.Queue(id: Overlay.Queue.toast.id, capacity: 2)))
        #expect(stage.phase(held) == .presenting)
    }

    @Test func queueThatShowsItsBacklogGoesBackToItsCapacity() {
        let ids = (0..<5).map { _ in stage.show(.toast) }
        let delayed = stage.show(Overlay(.toast) { $0.delay = .seconds(1) })
        #expect(stage.schedule.heldBack == [Overlay.Queue.toast.id: 2])
        stage.send(.expand(Overlay.Queue.toast.id))
        #expect(ids.map(stage.phase) == [.presented, .presented, .presented, .presenting, .presenting])
        #expect(stage.schedule.heldBack.isEmpty)
        ids.prefix(2).forEach { stage.send(.dismiss($0, .programmatic, animated: true)) }
        stage.advance(by: .seconds(1))
        #expect(stage.phase(delayed) == .queued)
    }

    @Test(arguments: [Overlay.Queue.Arrival.replacesWeaker, .postponesWeaker, .replacesOldest], [0, 1]) func loweredQueueTakesNobodyInAboveItsCapacity(_ arrival: Overlay.Queue.Arrival, capacity: Int)
    {
        var queue = Overlay.Queue(id: "lowered", capacity: 2, arrival: arrival)
        let shown = (0..<2).map { _ in stage.show(Overlay(queue: queue)) }
        queue.capacity = capacity
        stage.send(.configure(queue))
        let urgent = stage.show(Overlay(queue: queue, priority: 5))
        #expect((shown + [urgent]).map(stage.phase) == [.presented, .presented, .queued])
    }

    @Test func newestQueueLeavesAStrongerNoticeStanding() {
        let (strong, weak) = (stage.show(Overlay(queue: .hud, priority: 1)), stage.show(.hud))
        #expect(stage.phases(strong, weak) == [.presented, .queued])
    }

    @Test func queueOfTheNewestSkipsItsBacklog() {
        stage.send(.host(.init()))
        let queue = Overlay.Queue(id: "latest", arrival: .replacesOldest)
        let ids = (0..<4).map { _ in stage.show(Overlay(queue: queue)) }
        #expect(stage.schedule.entries.isEmpty)
        stage.send(.host(visible))
        #expect(ids.map(stage.phase) == [.finished(.replaced), .finished(.replaced), .finished(.replaced), .presenting])
        #expect(stage.schedule.entries.map(\.id) == [ids[3]])
    }

    @Test(arguments: [
        (Overlay.Reach.frontmost, [Overlay.Phase.presented, .dismissing(.dismissed(.programmatic)), .presenting]),
        (.presented, [.dismissing(.dismissed(.programmatic)), .dismissing(.dismissed(.programmatic)), .presenting]),
        (.everything, [.dismissing(.dismissed(.programmatic)), .dismissing(.dismissed(.programmatic)), .finished(.dismissed(.programmatic))])
    ]) func dismissalReachesWhatItNamesAlone(_ reach: Overlay.Reach, phases: [Overlay.Phase]) {
        let queue = Overlay.Queue(id: "pair", capacity: 2)
        let ids = (0..<3).map { _ in stage.show(Overlay(queue: queue)) }
        stage.send(.dismissAll(reach, in: queue.id, animated: true))
        #expect(ids.map(stage.phase) == phases)
    }

    @Test func dismissalOfOneQueueLeavesTheOthers() {
        let (toast, dialog) = (stage.show(.toast), stage.show(.dialog))
        stage.send(.dismissAll(.everything, in: Overlay.Queue.toast.id, animated: true))
        #expect(stage.phases(toast, dialog) == [.dismissing(.dismissed(.programmatic)), .presented])
    }

    @Test func frontmostCardIsAskedBeforeItCloses() {
        let id = stage.show(Overlay(.dialog) { $0.shouldClose = { _ in false } })
        #expect(stage.send(.dismissAll(.frontmost, in: nil, animated: true)) == [.confirmClose(id, .programmatic)])
    }

    // --- [READING]

    @Test func higherLevelLiesAboveWhateverCameFirst() {
        let ids = [Overlay.Queue.notch, .toast, .dialog, .floating].map { stage.show(Overlay(queue: $0)) }
        #expect(stage.schedule.entries.map(\.id) == ids.reversed())
    }

    @Test func modalCoversStrangersAndNothingItOpened() {
        let (stranger, dialog) = (stage.show(.toast), stage.show(.dialog))
        let child = stage.show(Overlay(queue: .floating), parent: dialog)
        let grandchild = stage.show(Overlay(queue: .floating), parent: child)
        #expect([stranger, dialog, child, grandchild].map { stage.schedule.isBlocked($0, by: stage.schedule.modal?.id) } == [true, false, false, false])
        stage.send(.dismiss(stranger, .gesture, animated: true))
        #expect(stage.phase(stranger) == .presented)
    }

    @Test func cardThatDimsItsWindowLeavesItUsableAndGivesWayToAModal() {
        let mark = stage.show(Overlay(.banner) { $0.interaction = .nonmodal(Overlay.Backdrop()) })
        #expect(stage.schedule.backdropOwner?.id == mark)
        #expect(stage.schedule.modal == nil)
        let dialog = stage.show(.dialog)
        #expect(stage.schedule.backdropOwner?.id == dialog)
    }

    @Test func backdropStaysUntilItsModalHasLeft() {
        let id = stage.show(.dialog)
        stage.send(.dismiss(id, .programmatic, animated: true))
        #expect(stage.schedule.modal == nil)
        #expect(stage.schedule.backdropOwner?.id == id)
    }

    @Test(arguments: [false, true]) func pointerOrReaderOverOneCardHoldsEveryCardOfItsStack(reading: Bool) {
        let timed = Overlay(.banner) { $0.timeout = .seconds(4) }
        let (lower, upper) = (stage.show(timed), stage.show(timed))
        stage.advance(by: .seconds(3))
        func hold(_ active: Bool) -> OverlaySchedule.Input { reading ? .readingHeld(lower, active) : .hovered(lower, active) }
        stage.send(hold(true))
        stage.advance(by: .seconds(10))
        #expect(stage.phases(lower, upper) == [.presented, .presented])
        stage.send(hold(false))
        stage.advance(by: .milliseconds(999))
        #expect(stage.phases(lower, upper) == [.presented, .presented])
        stage.advance(by: .milliseconds(1))
        #expect(stage.phases(lower, upper) == [.dismissing(.timedOut), .dismissing(.timedOut)])
    }

    @Test(arguments: [
        OverlaySchedule.Host(isAttached: true, exposure: .hidden), .init(isAttached: true, exposure: .visible(acceptsInput: true, activity: .paused)),
        .init(isAttached: true, exposure: visible.exposure, isSuspended: true)
    ]) func timeNobodyCanReadIsNotCounted(_ covered: OverlaySchedule.Host) {
        let id = stage.show(Overlay(.toast) { $0.timeout = .seconds(1) })
        stage.advance(by: .milliseconds(400))
        let visible = stage.schedule.host
        stage.send(.host(covered))
        stage.advance(by: .seconds(60))
        stage.send(.host(visible))
        stage.advance(by: .milliseconds(599))
        #expect(stage.phase(id) == .presented)
        stage.advance(by: .milliseconds(1))
        #expect(stage.phase(id) == .dismissing(.timedOut))
    }

    @Test(arguments: [(false, 4), (true, 2)]) func aCoveredCardSpendsTimeOnlyWhileItsCollapsedStackIsOpen(unfolds: Bool, remaining: Int) {
        let timed = Overlay(.toast) { $0.timeout = .seconds(4) }
        let (behind, front) = (stage.show(timed), stage.show(timed))
        stage.advance(by: .seconds(1))
        stage.send(.unfolded(front, unfolds))
        #expect(stage.schedule.entries[id: behind]?.exposure.isVisible == unfolds)
        stage.advance(by: .seconds(2))
        stage.send(.unfolded(behind, false))
        #expect(stage.schedule.entries[id: behind]?.exposure.isVisible == false)
        stage.advance(by: .seconds(1))
        #expect(stage.phases(behind, front) == [.presented, .dismissing(.timedOut)])
        #expect(stage.schedule.deadline == stage.time + .seconds(remaining))
        stage.advance(by: .seconds(remaining))
        #expect(stage.phase(behind) == .dismissing(.timedOut))
    }

    @Test(arguments: [false, true]) func foldingACollapsedStackDropsHoverButKeepsAnExplicitReadingHold(reading: Bool) {
        let timed = Overlay(.toast) { $0.timeout = .seconds(4) }
        let (behind, front) = (stage.show(timed), stage.show(timed))
        stage.send(.unfolded(front, true))
        stage.send(.hovered(behind, true))
        stage.send(.readingHeld(behind, reading))
        #expect(stage.schedule.deadline == nil)
        stage.send(.unfolded(front, false))
        #expect(stage.schedule.deadline == (reading ? nil : .seconds(4)))
        stage.advance(by: .seconds(1))
        stage.send(.readingHeld(behind, false))
        stage.advance(by: .seconds(3))
        #expect(stage.phase(front) == (reading ? .presented : .dismissing(.timedOut)))
        stage.advance(by: .seconds(1))
        #expect(stage.phases(behind, front) == [.presented, .dismissing(.timedOut)])
    }

    @Test func pointerThatWasOverACoveredWindowHoldsNothing() {
        let id = stage.show(Overlay(.toast) { $0.timeout = .seconds(1) })
        stage.send(.hovered(id, true))
        stage.send(.host(.init(isAttached: true, exposure: .hidden)))
        stage.send(.host(visible))
        stage.advance(by: .seconds(1))
        #expect(stage.phase(id) == .dismissing(.timedOut))
    }

    @Test(arguments: [(Overlay.Interaction.passive, Overlay.Phase.dismissing(.timedOut)), (.nonmodal(), .presented)]) func windowBehindShowsWhatNeedsNoInput(
        _ interaction: Overlay.Interaction, phase: Overlay.Phase
    ) {
        stage.send(.host(.init(isAttached: true, exposure: .visible(acceptsInput: false, activity: .active))))
        let id = stage.show(Overlay(.toast) { ($0.interaction, $0.timeout) = (interaction, .seconds(1)) })
        stage.advance(by: .seconds(1))
        #expect(stage.phase(id) == phase)
    }

    @Test func timeStartsOnceTheCardHasComeIn() {
        let id = Overlay.Presentation.ID()
        stage.send(.submit(.init(id: id, Overlay(.toast) { $0.timeout = .seconds(1) })))
        stage.advance(by: .seconds(60))
        #expect(stage.phase(id) == .presenting)
        #expect([stage.send(.presented(id)), stage.send(.presented(id))] == [[.publish(.presented(id, in: .toast))], []])
    }

    @Test func panelIsReadAgainWhereItsWindowComesBack() {
        let id = stage.show(Overlay(.hud) { $0.timeout = .seconds(1) })
        stage.send(.exposed(id, .hidden))
        [.init(), visible].forEach { stage.send(.host($0)) }
        stage.advance(by: .seconds(1))
        #expect(stage.phase(id) == .dismissing(.timedOut))
    }

    @Test func postponedNoticeIsReadOutOnce() {
        let notice = OverlaySchedule.Request(Overlay(.hud) { ($0.queue.arrival, $0.announcement) = (.postponesWeaker, "Saved") })
        let urgent = OverlaySchedule.Request(Overlay(.hud) { ($0.queue.arrival, $0.priority) = (.postponesWeaker, 1) })
        func announcements(_ inputs: [OverlaySchedule.Input]) -> [Overlay.Presentation.ID] {
            inputs.flatMap(stage.send).compactMap { effect in
                switch effect {
                case .announce(let id): id
                case .announceEscape, .confirmClose, .publish: nil
                }
            }
        }
        #expect(announcements([.submit(notice), .presented(notice.id)]) == [notice.id])
        #expect(announcements([.submit(urgent), .presented(urgent.id), .removed(notice.id)]).isEmpty)
        #expect(stage.phases(notice.id, urgent.id) == [.queued, .presented])
        #expect(announcements([.withdraw(urgent.id, animated: true), .presented(notice.id)]).isEmpty)
        #expect(stage.phase(notice.id) == .presented)
    }

    @Test func announcementWaitsUntilTheDialogAboveIsGone() {
        let dialog = stage.show(.dialog)
        let toast = Overlay.Presentation.ID()
        stage.send(.submit(.init(id: toast, Overlay(.toast) { $0.announcement = "Saved" })))
        let covered = stage.send(.presented(toast))
        let uncovered = stage.send(.dismiss(dialog, .programmatic, animated: true))
        #expect(!covered.contains(.announce(toast)))
        #expect(uncovered.contains(.announce(toast)))
    }

    // --- [DISMISSAL]

    @Test func onlyConsecutiveEscapesAtTheSameFrontCardDismissIt() {
        let id = stage.show(Overlay(queue: .dialog, escapeHint: .init()))
        let front = OverlaySchedule.Request(.toast)
        let interruptions: [[OverlaySchedule.Input]] = [
            [.disarm(id)], [.host(.init(isAttached: true, exposure: .hidden)), .host(visible)], [.exposed(id, .hidden), .exposed(id, visible.exposure)],
            [.submit(front), .dismiss(front.id, .programmatic, animated: false), .removed(front.id)]
        ]
        interruptions.forEach { inputs in
            #expect(stage.send(.escape(nil)) == [.announceEscape])
            #expect(stage.schedule.entries[id: id]?.isEscapeArmed == true)
            inputs.forEach { stage.send($0) }
            #expect(stage.schedule.entries[id: id]?.isEscapeArmed == false)
        }
        #expect(stage.send(.escape(nil)) == [.announceEscape])
        stage.send(.disarm(front.id))
        stage.send(.escape(nil))
        #expect(stage.phase(id) == .dismissing(.dismissed(.escape)))
    }

    @Test(arguments: [DismissReason.programmatic, .escape, .backdrop, .gesture, .resignedKey], [true, false]) func overlayStaysOrLeavesAsItsOwnerAnswers(_ reason: DismissReason, closes: Bool) {
        let id = stage.show(Overlay(.dialog) { ($0.interaction, $0.shouldClose) = (.modal(), { _ in closes }) })
        #expect(stage.send(.dismiss(id, reason, animated: true)) == [.confirmClose(id, reason)])
        #expect(stage.phase(id) == .confirmingClose(reason))
        stage.send(.answer(id, reason, closes: closes))
        #expect(stage.phase(id) == (closes ? .dismissing(.dismissed(reason)) : .presented))
    }

    @Test func openQuestionIsAskedOnceAndAnsweredForItsOwnReason() {
        let id = stage.show(Overlay(queue: .dialog, escapeHint: .init(), shouldClose: { _ in false }))
        let inputs: [OverlaySchedule.Input] = [
            .escape(nil), .escape(nil), .reply(id), .dismiss(id, .programmatic, animated: true), .answer(id, .programmatic, closes: true), .answer(id, .escape, closes: false), .escape(nil)
        ]
        #expect(inputs.map(stage.send) == [[.announceEscape], [.confirmClose(id, .escape)], [], [], [], [.publish(.answered(id, .escape, closes: false))], [.announceEscape]])
        #expect(stage.phase(id) == .presented)
    }

    @Test func cardLeavingAHiddenWindowIsGoneAtOnce() {
        let id = stage.show(.dialog)
        stage.send(.dismiss(id, .programmatic, animated: true))
        stage.send(.host(.init(isAttached: true, exposure: .hidden)))
        #expect(stage.phase(id) == .finished(.dismissed(.programmatic)))
    }

    @Test(arguments: [(DismissReason.escape, false), (.backdrop, false), (.gesture, false), (.outsideClick, false), (.programmatic, true), (.resignedKey, true), (.closed, true)])
    func lockedOverlayLeavesForItsOwnerAlone(_ reason: DismissReason, closes: Bool) {
        let id = stage.show(Overlay(.dialog) { $0.allowsInteractiveDismissal = false })
        stage.send(.dismiss(id, reason, animated: true))
        #expect(stage.phase(id) == (closes ? .dismissing(.dismissed(reason)) : .presented))
    }

    @Test func overlayTakesWhatItOpenedWithIt() {
        let owner = stage.show(.palette)
        let (child, waiting) = (stage.show(.dialog, parent: owner), stage.show(.dialog, parent: owner))
        let grandchild = stage.show(.toast, parent: child)
        stage.send(.dismiss(owner, .programmatic, animated: true))
        let late = stage.show(.toast, parent: owner)
        #expect(stage.phases(child, waiting, grandchild, late) == Array(repeating: .finished(.ownerReleased), count: 4))
    }

    @Test func closedControllerRefusesWhatComesAfter() {
        let shown = stage.show(.dialog)
        stage.send(.invalidate)
        let late = stage.show(.toast)
        #expect(stage.phases(shown, late) == [.finished(.invalidated), .finished(.invalidated)])
        #expect(stage.send(.reserve(.init(queue: .toast, priority: 1))).isEmpty)
    }

    // --- [MODEL]

    @Test static func everyRequestEndsOnceAndNoQueueOverflows() async {
        enum Action: Sendable { case submit, present, remove, dismiss, reply, hover, unfold, attach }
        let actions: [Action] = [.submit, .submit, .submit, .submit, .submit, .present, .present, .remove, .remove, .dismiss, .reply, .hover, .unfold, .attach]
        let queues = [Overlay.Queue.dialog, .toast, .hud, .floating, Overlay.Queue(id: "paced", capacity: 2, refillDelay: .milliseconds(200))]
        let offer = zip(Gen.int(in: queues.indices), Gen.int(in: 0...3), Gen.bool, Gen.bool).map { queue, priority, timed, required in
            Overlay(queue: queues[queue], priority: priority, timeout: timed ? .milliseconds(300) : nil, requiresReplaced: required)
        }
        let step = zip(Gen.int(in: actions.indices).map { actions[$0] }, Gen.int(in: 0...7), offer, Gen.bool, Gen.int(in: 0...150))
        await propertyCheck(
            count: 200, input: step.array(of: 1...80),
            perform: { steps in
                let stage = Stage()
                var ids: [Overlay.Presentation.ID] = []
                steps.enumerated().forEach { index, operation in
                    let (action, offset, proposed, enabled, delay) = operation
                    let id = ids.reversed().dropFirst(offset % max(1, ids.count)).first ?? Overlay.Presentation.ID()
                    let input: OverlaySchedule.Input =
                        switch action {
                        case .submit: .submit(.init(proposed, replaces: enabled ? id : nil))
                        case .present: .presented(id)
                        case .remove: .removed(id)
                        case .dismiss: .dismiss(id, .programmatic, animated: true)
                        case .reply: .reply(id)
                        case .hover: .hovered(id, enabled)
                        case .unfold: .unfolded(id, enabled)
                        case .attach: .host(.init(isAttached: enabled, exposure: visible.exposure))
                        }
                    stage.send(input)
                    let submitted: [Overlay.Presentation.ID] =
                        switch input {
                        case .submit(let request): [request.id]
                        default: []
                        }
                    ids += submitted
                    let live = Dictionary(grouping: stage.schedule.entries.filter(\.isLive), by: \.overlay.queue)
                    #expect(live.allSatisfy { queue, entries in entries.count <= queue.capacity }, "step \(index)")
                    #expect(stage.schedule.deadline.map { $0 > stage.time } != false, "step \(index) wakes without moving on")
                    stage.advance(by: .milliseconds(delay))
                }
                stage.send(.invalidate)
                let finished = stage.ended.map(\.id)
                #expect(finished.count == ids.count)
                #expect(Set(finished) == Set(ids))
            }, sourceLocation: #Testing::sourceLocation)
    }
}
