internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Stage {
    var schedule = OverlaySchedule()
    var time = Duration.zero
    var ended: [(id: Overlay.Presentation.ID, reason: Overlay.EndReason)] = []
    var shown: Set<Overlay.Presentation.ID> = []

    init(isAttached: Bool = true) { send(.host(.init(isAttached: isAttached, exposure: visible.exposure))) }

    @discardableResult func send(_ input: OverlaySchedule.Input) -> [OverlaySchedule.Effect] {
        let effects = schedule.receive(input, at: time)
        ended += effects.compactMap { effect in
            switch effect {
            case .publish(.finished(let id, _, let reason)): (id, reason)
            case .confirmClose, .announce, .announceEscape, .publish: nil
            }
        }
        shown.formUnion(schedule.entries.ids)
        return effects
    }

    func show(
        _ overlay: Overlay, replacing previous: Overlay.Presentation.ID? = nil, parent: Overlay.Presentation.ID? = nil, holdsAutomaticTimeout: Bool? = nil
    ) -> Overlay.Presentation.ID {
        let request = OverlaySchedule.Request(overlay, replaces: previous, parent: parent, holdsAutomaticTimeout: holdsAutomaticTimeout)
        send(.submit(request))
        send(.presented(request.id))
        return request.id
    }

    func advance(by duration: Duration) {
        let target = time + duration
        sequence(state: ()) { _ in self.schedule.deadline }.lazy.prefix(while: { self.time < $0 && $0 <= target }).forEach { deadline in
            time = deadline
            send(.wake)
        }
        time = target
        #expect(schedule.deadline.map { $0 > time } != false)
    }

    func phase(_ id: Overlay.Presentation.ID) -> Overlay.Phase? {
        schedule.entries[id: id]?.phase ?? schedule.waiting[id: id].map { _ in .queued } ?? ended.last { $0.id == id }.map { .finished($0.reason) }
    }
    func phases(_ ids: Overlay.Presentation.ID...) -> [Overlay.Phase?] { ids.map(phase) }
}

private let visible = OverlaySchedule.Host(isAttached: true, exposure: .visible(acceptsInput: true, activity: .active))

private func unknown() -> Overlay.Presentation.ID { OverlaySchedule.Request(.toast).id }

private func overlay(_ lane: Overlay.Lane, _ change: (inout Overlay) -> Void = { _ in }) -> Overlay { Overlay(Overlay(lane: lane), change) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ADMISSION]

@Test func replacementEndsWhenItsTargetIsGone() {
    let stage = Stage()
    let late = stage.show(.toast, replacing: unknown())
    let lenient = stage.show(overlay(.toast) { $0.requiresReplaced = false }, replacing: unknown())
    #expect(stage.phases(late, lenient) == [.finished(.replacementUnavailable), .presented])
}

@Test func nextDialogWaitsUntilTheLastOneLeftTheScreen() {
    let stage = Stage()
    let (first, second) = (stage.show(.dialog), stage.show(.dialog))
    stage.send(.dismiss(first, .programmatic, animated: true))
    #expect(stage.phases(first, second) == [.dismissing(.dismissed(.programmatic)), .queued])
    stage.send(.removed(first))
    #expect(stage.phases(first, second) == [.finished(.dismissed(.programmatic)), .presenting])
}

@Test func waitingRequestsComeInTheirOrderAndAnUpdateKeepsItsPlace() {
    let stage = Stage()
    let ids = (0..<3).map { _ in stage.show(.dialog) }
    let update = stage.show(.dialog, replacing: ids[1])
    stage.send(.withdraw(ids[0], animated: true))
    stage.send(.removed(ids[0]))
    #expect(stage.phases(ids[1], update, ids[2]) == [.finished(.replaced), .presenting, .queued])
}

@Test(arguments: [(true, Overlay.Phase.finished(.replacementUnavailable)), (false, .presenting)]) func updateOnItsWayOutlivesItsTargetWhereItMay(_ requiresReplaced: Bool, late: Overlay.Phase) {
    let stage = Stage()
    let shown = stage.show(.toast)
    let update = stage.show(overlay(.toast) { ($0.delay, $0.requiresReplaced) = (.seconds(1), requiresReplaced) }, replacing: shown)
    stage.send(.dismissUnlessReplaced(shown))
    #expect(stage.phases(shown, update) == [.presented, .queued])
    stage.send(.dismiss(shown, .programmatic, animated: true))
    stage.advance(by: .seconds(1))
    stage.send(.dismissUnlessReplaced(shown))
    #expect(stage.phases(shown, update) == [.dismissing(.dismissed(.programmatic)), late])
}

@Test(arguments: [(Overlay.Handoff.crossfade, true), (.cut, false)]) func replacementStatesHowBothCardsChangeOver(_ handoff: Overlay.Handoff, isAnimated: Bool) {
    let stage = Stage()
    let shown = stage.show(.toast)
    let next = stage.show(overlay(.toast) { $0.handoff = handoff }, replacing: shown)
    let entries = [shown, next].map { stage.schedule.entries[id: $0] }
    #expect(entries.map { $0?.handoff } == [handoff, handoff])
    #expect(entries.map { $0?.isAnimated } == [isAnimated, isAnimated])
}

@Test func updateThatMayNotAnimateTakesItsTargetAwayAtOnce() {
    let stage = Stage()
    let shown = stage.show(.toast)
    stage.send(.submit(.init(overlay(.toast), replaces: shown, animated: false)))
    #expect(stage.schedule.entries[id: shown]?.isAnimated == false)
}

@Test func newestFloatingPanelTakesTheFreePlace() {
    let stage = Stage()
    let lane = Overlay.Lane(id: "stack", capacity: 2, order: .lifo)
    let ids = (0..<4).map { _ in stage.show(overlay(lane)) }
    stage.send(.dismiss(ids[0], .programmatic, animated: true))
    #expect(ids.dropFirst().map(stage.phase) == [.presented, .queued, .presenting])
}

@Test(arguments: [(Overlay.Lane.Arrival.waits, Overlay.Phase.presented, Overlay.Phase.queued), (.replacesWeaker, .finished(.replaced), .presenting), (.postponesWeaker, .queued, .presenting)])
func strongerRequestTakesAFullLane(_ arrival: Overlay.Lane.Arrival, weak: Overlay.Phase, strong: Overlay.Phase) {
    let stage = Stage()
    let lane = Overlay.Lane(id: "claims", arrival: arrival)
    let low = stage.show(overlay(lane) { $0.priority = 1 })
    let high = unknown()
    stage.send(.submit(.init(id: high, overlay(lane) { $0.priority = 2 })))
    stage.send(.removed(low))
    #expect(stage.phases(low, high) == [weak, strong])
}

@Test func postponedNoticeReturnsWithTheTimeItHadLeft() {
    let stage = Stage()
    let lane = Overlay.Lane(id: "claims", arrival: .postponesWeaker)
    let low = stage.show(overlay(lane) { ($0.priority, $0.timeout) = (1, .seconds(4)) })
    stage.advance(by: .seconds(3))
    let high = stage.show(overlay(lane) { $0.priority = 2 })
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
    let stage = Stage()
    let automatic = stage.show(overlay(Overlay.Lane(id: "automatic")) { $0.timeout = .seconds(4) }, holdsAutomaticTimeout: true)
    let stated = stage.show(overlay(Overlay.Lane(id: "stated")) { $0.timeout = .seconds(4) })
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
    let stage = Stage()
    let volume = stage.show(overlay(.hud) { $0.timeout = .seconds(3) })
    stage.advance(by: .seconds(2))
    stage.send(.renewed(volume))
    stage.advance(by: .seconds(2))
    #expect(stage.phase(volume) == .presented)
    stage.advance(by: .seconds(1))
    #expect(stage.phase(volume) == .dismissing(.timedOut))
}

@Test(arguments: [false, true]) func messageRenewedBehindAStrongerOneReturnsWithItsWholeTime(leftTheScreen: Bool) {
    let stage = Stage()
    let lane = Overlay.Lane(id: "levels", arrival: .postponesWeaker)
    let volume = stage.show(overlay(lane) { $0.timeout = .seconds(3) })
    stage.advance(by: .seconds(2))
    let urgent = stage.show(overlay(lane) { $0.priority = 1 })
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
    let stage = Stage()
    let lane = Overlay.Lane(id: "claims", arrival: .postponesWeaker)
    let first = stage.show(overlay(lane))
    let update = stage.show(overlay(lane), replacing: first)
    stage.send(.removed(first))
    let urgent = stage.show(overlay(lane) { $0.priority = 1 })
    stage.send(.removed(update))
    stage.send(.dismiss(urgent, .programmatic, animated: true))
    #expect(stage.phase(update) == .presenting)
}

@Test func reservationClearsItsLaneAndHoldsItUntilReleased() {
    let stage = Stage()
    let shown = stage.show(.toast)
    let reservation = Overlay.Reservation(lane: .toast, priority: 1)
    stage.send(.reserve(reservation))
    let (waiting, equal, other) = (stage.show(.toast), stage.show(overlay(.toast) { $0.priority = 1 }), stage.show(.banner))
    #expect(stage.phases(shown, waiting, equal, other) == [.dismissing(.replaced), .queued, .presented, .presented])
    stage.send(.release(reservation.id))
    #expect(stage.phase(waiting) == .presenting)
}

@Test func freedPlaceStaysEmptyForTheRefillDelay() {
    let stage = Stage()
    let lane = Overlay.Lane(id: "paced", refillDelay: .milliseconds(250))
    let (first, second) = (stage.show(overlay(lane)), stage.show(overlay(lane)))
    stage.send(.dismiss(first, .programmatic, animated: true))
    stage.advance(by: .milliseconds(249))
    #expect(stage.phase(second) == .queued)
    stage.advance(by: .milliseconds(1))
    #expect(stage.phase(second) == .presenting)
}

@Test func cardsOfAPacedLaneComeOneByOneWhileSomebodyCanSeeThem() {
    let stage = Stage(isAttached: false)
    let lane = Overlay.Lane(id: "paced", capacity: 2, refillDelay: .milliseconds(250))
    let ids = (0..<2).map { _ in stage.show(overlay(lane)) }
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
    let stage = Stage()
    let search = overlay(.toast) { $0.debounce = .init(for: .milliseconds(200), key: "search") }
    let save = stage.show(overlay(.toast) { ($0.debounce, $0.delay) = (.init(for: .milliseconds(200), key: "save"), .seconds(1)) })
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
    let stage = Stage(isAttached: false)
    let lane = Overlay.Lane(id: "short", waitingLimit: 2)
    let ids = [1, 3, 2].map { priority in stage.show(overlay(lane) { $0.priority = priority }) }
    #expect(ids.map(stage.phase) == [.finished(.overflowed), .queued, .queued])
}

@Test func laneOfNoCapacityHoldsItsRequestsUntilItIsRaised() {
    let stage = Stage()
    let shown = stage.show(.toast)
    stage.send(.configure(Overlay.Lane(id: "toast", capacity: 0)))
    let held = stage.show(.toast)
    #expect(stage.phase(shown) == .presented)
    stage.send(.dismiss(shown, .programmatic, animated: true))
    #expect(stage.phase(held) == .queued)
    stage.send(.configure(Overlay.Lane(id: "toast", capacity: 2)))
    #expect(stage.phase(held) == .presenting)
}

@Test func laneThatShowsItsBacklogGoesBackToItsCapacity() {
    let stage = Stage()
    let ids = (0..<5).map { _ in stage.show(.toast) }
    let delayed = stage.show(overlay(.toast) { $0.delay = .seconds(1) })
    #expect(stage.schedule.heldBack == ["toast": 2])
    stage.send(.expand("toast"))
    #expect(ids.map(stage.phase) == [.presented, .presented, .presented, .presenting, .presenting])
    #expect(stage.schedule.heldBack.isEmpty)
    ids.prefix(2).forEach { stage.send(.dismiss($0, .programmatic, animated: true)) }
    stage.advance(by: .seconds(1))
    #expect(stage.phase(delayed) == .queued)
}

@Test(arguments: [Overlay.Lane.Arrival.replacesWeaker, .postponesWeaker, .replacesOldest], [0, 1]) func loweredLaneTakesNobodyInAboveItsCapacity(_ arrival: Overlay.Lane.Arrival, capacity: Int) {
    let stage = Stage()
    var lane = Overlay.Lane(id: "lowered", capacity: 2, arrival: arrival)
    let shown = (0..<2).map { _ in stage.show(overlay(lane)) }
    lane.capacity = capacity
    stage.send(.configure(lane))
    let urgent = stage.show(overlay(lane) { $0.priority = 5 })
    #expect((shown + [urgent]).map(stage.phase) == [.presented, .presented, .queued])
}

@Test func newestLaneLeavesAStrongerNoticeStanding() {
    let stage = Stage()
    let (strong, weak) = (stage.show(overlay(.hud) { $0.priority = 1 }), stage.show(.hud))
    #expect(stage.phases(strong, weak) == [.presented, .queued])
}

@Test func laneOfTheNewestSkipsItsBacklog() {
    let stage = Stage(isAttached: false)
    let lane = Overlay.Lane(id: "latest", arrival: .replacesOldest)
    let ids = (0..<4).map { _ in stage.show(overlay(lane)) }
    stage.send(.host(.init(isAttached: true, exposure: .visible(acceptsInput: true, activity: .active))))
    #expect(ids.map(stage.phase) == [.finished(.replaced), .finished(.replaced), .finished(.replaced), .presenting])
    #expect(stage.shown == [ids[3]])
}

@Test(arguments: [
    (Overlay.Reach.frontmost, [Overlay.Phase.presented, .dismissing(.dismissed(.programmatic)), .presenting]),
    (.presented, [.dismissing(.dismissed(.programmatic)), .dismissing(.dismissed(.programmatic)), .presenting]),
    (.everything, [.dismissing(.dismissed(.programmatic)), .dismissing(.dismissed(.programmatic)), .finished(.dismissed(.programmatic))])
]) func dismissalReachesWhatItNamesAlone(_ reach: Overlay.Reach, phases: [Overlay.Phase]) {
    let stage = Stage()
    let lane = Overlay.Lane(id: "pair", capacity: 2)
    let ids = (0..<3).map { _ in stage.show(overlay(lane)) }
    stage.send(.dismissAll(reach, in: lane.id, animated: true))
    #expect(ids.map(stage.phase) == phases)
}

@Test func dismissalOfOneLaneLeavesTheOthers() {
    let stage = Stage()
    let (toast, dialog) = (stage.show(.toast), stage.show(.dialog))
    stage.send(.dismissAll(.everything, in: Overlay.Lane.toast.id, animated: true))
    #expect(stage.phases(toast, dialog) == [.dismissing(.dismissed(.programmatic)), .presented])
}

@Test func frontmostCardIsAskedBeforeItCloses() {
    let stage = Stage()
    let id = stage.show(Overlay(.dialog) { $0.shouldClose = { _ in false } })
    #expect(stage.send(.dismissAll(.frontmost, in: nil, animated: true)) == [.confirmClose(id, .programmatic)])
}

// --- [READING]

@Test func higherBandLiesAboveWhateverCameFirst() {
    let stage = Stage()
    let ids = [Overlay.Lane.notch, .toast, .dialog, .floating].map { stage.show(overlay($0)) }
    #expect(stage.schedule.entries.map(\.id) == ids.reversed())
}

@Test func modalCoversStrangersAndNothingItOpened() {
    let stage = Stage()
    let (stranger, dialog) = (stage.show(.toast), stage.show(.dialog))
    let child = stage.show(overlay(.floating), parent: dialog)
    let grandchild = stage.show(overlay(.floating), parent: child)
    #expect([stranger, dialog, child, grandchild].map { stage.schedule.isBlocked($0, by: stage.schedule.modal?.id) } == [true, false, false, false])
    stage.send(.dismiss(stranger, .gesture, animated: true))
    #expect(stage.phase(stranger) == .presented)
}

@Test func cardThatDimsItsWindowLeavesItUsableAndGivesWayToAModal() {
    let stage = Stage()
    let mark = stage.show(overlay(.banner) { $0.interaction = .nonmodal(Overlay.Backdrop()) })
    #expect(stage.schedule.backdropOwner?.id == mark)
    #expect(stage.schedule.modal == nil)
    let dialog = stage.show(.dialog)
    #expect(stage.schedule.backdropOwner?.id == dialog)
}

@Test func backdropStaysUntilItsModalHasLeft() {
    let stage = Stage()
    let id = stage.show(.dialog)
    stage.send(.dismiss(id, .programmatic, animated: true))
    #expect(stage.schedule.modal == nil)
    #expect(stage.schedule.backdropOwner?.id == id)
}

@Test(arguments: [OverlaySchedule.Input.readingHeld, OverlaySchedule.Input.hovered]) func pointerOrReaderOverOneCardHoldsEveryCardOfItsStack(
    _ hold: @Sendable (Overlay.Presentation.ID, Bool) -> OverlaySchedule.Input
) {
    let stage = Stage()
    let timed = Overlay(.banner) { $0.timeout = .seconds(4) }
    let (lower, upper) = (stage.show(timed), stage.show(timed))
    stage.advance(by: .seconds(3))
    stage.send(hold(lower, true))
    stage.advance(by: .seconds(10))
    #expect(stage.phases(lower, upper) == [.presented, .presented])
    stage.send(hold(lower, false))
    stage.advance(by: .milliseconds(999))
    #expect(stage.phases(lower, upper) == [.presented, .presented])
    stage.advance(by: .milliseconds(1))
    #expect(stage.phases(lower, upper) == [.dismissing(.timedOut), .dismissing(.timedOut)])
}

@Test(arguments: [
    OverlaySchedule.Host(isAttached: true, exposure: .hidden), .init(isAttached: true, exposure: .visible(acceptsInput: true, activity: .paused)),
    .init(isAttached: true, exposure: .visible(acceptsInput: true, activity: .active), isSuspended: true)
]) func timeNobodyCanReadIsNotCounted(_ covered: OverlaySchedule.Host) {
    let stage = Stage()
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

@Test func cardBehindTheFrontOfADeckKeepsItsTime() {
    let stage = Stage()
    let timed = Overlay(.toast) { $0.timeout = .seconds(4) }
    let (behind, front) = (stage.show(timed), stage.show(timed))
    stage.advance(by: .seconds(4))
    #expect(stage.phases(behind, front) == [.presented, .dismissing(.timedOut)])
    stage.advance(by: .seconds(4))
    #expect(stage.phase(behind) == .dismissing(.timedOut))
}

@Test func pointerThatWasOverACoveredWindowHoldsNothing() {
    let stage = Stage()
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
    let stage = Stage()
    stage.send(.host(.init(isAttached: true, exposure: .visible(acceptsInput: false, activity: .active))))
    let id = stage.show(overlay(.toast) { ($0.interaction, $0.timeout) = (interaction, .seconds(1)) })
    stage.advance(by: .seconds(1))
    #expect(stage.phase(id) == phase)
}

@Test func timeStartsOnceTheCardHasComeIn() {
    let stage = Stage()
    let id = unknown()
    stage.send(.submit(.init(id: id, Overlay(.toast) { $0.timeout = .seconds(1) })))
    stage.advance(by: .seconds(60))
    #expect(stage.phase(id) == .presenting)
    #expect([stage.send(.presented(id)), stage.send(.presented(id))] == [[.publish(.presented(id, in: .toast))], []])
}

@Test func panelIsReadAgainWhereItsWindowComesBack() {
    let stage = Stage()
    let id = stage.show(Overlay(.hud) { $0.timeout = .seconds(1) })
    stage.send(.exposed(id, .hidden))
    [.init(), visible].forEach { stage.send(.host($0)) }
    stage.advance(by: .seconds(1))
    #expect(stage.phase(id) == .dismissing(.timedOut))
}

@Test func postponedNoticeIsReadOutOnce() {
    let stage = Stage()
    let notice = OverlaySchedule.Request(Overlay(.hud) { ($0.lane.arrival, $0.announcement) = (.postponesWeaker, "Saved") })
    let urgent = OverlaySchedule.Request(Overlay(.hud) { ($0.lane.arrival, $0.priority) = (.postponesWeaker, 1) })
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
    let stage = Stage()
    let dialog = stage.show(.dialog)
    let toast = unknown()
    stage.send(.submit(.init(id: toast, Overlay(.toast) { $0.announcement = "Saved" })))
    let covered = stage.send(.presented(toast))
    let uncovered = stage.send(.dismiss(dialog, .programmatic, animated: true))
    #expect(!covered.contains(.announce(toast)))
    #expect(uncovered.contains(.announce(toast)))
}

// --- [DISMISSAL]

@Test func secondEscapeClosesAndAnythingBetweenDisarmsTheFirst() {
    let stage = Stage()
    let id = stage.show(overlay(.dialog) { $0.requiresTwoStageEscape = true })
    let steps: [(OverlaySchedule.Input, Bool)] = [
        (.escape(nil), true), (.disarm(id), false), (.escape(nil), true), (.host(.init(isAttached: true, exposure: .hidden)), false),
        (.host(.init(isAttached: true, exposure: .visible(acceptsInput: true, activity: .active))), false), (.escape(nil), true)
    ]
    let armed = steps.map { input, _ in
        stage.send(input)
        return stage.schedule.entries[id: id]?.isEscapeArmed == true
    }
    #expect(armed == steps.map(\.1))
    stage.send(.escape(nil))
    #expect(stage.phase(id) == .dismissing(.dismissed(.escape)))
}

@Test(arguments: [DismissReason.programmatic, .escape, .backdrop, .gesture, .resignedKey], [true, false]) func overlayStaysOrLeavesAsItsOwnerAnswers(_ reason: DismissReason, closes: Bool) {
    let stage = Stage()
    let id = stage.show(overlay(.dialog) { ($0.interaction, $0.shouldClose) = (.modal(), { _ in closes }) })
    #expect(stage.send(.dismiss(id, reason, animated: true)) == [.confirmClose(id, reason)])
    #expect(stage.phase(id) == .confirmingClose(reason))
    stage.send(.answer(id, reason, closes: closes))
    #expect(stage.phase(id) == (closes ? .dismissing(.dismissed(reason)) : .presented))
}

@Test func openQuestionIsAskedOnceAndAnsweredForItsOwnReason() {
    let stage = Stage()
    let id = stage.show(overlay(.dialog) { ($0.requiresTwoStageEscape, $0.shouldClose) = (true, { _ in false }) })
    let inputs: [OverlaySchedule.Input] = [
        .escape(nil), .escape(nil), .dismiss(id, .programmatic, animated: true), .answer(id, .programmatic, closes: true), .answer(id, .escape, closes: false), .escape(nil)
    ]
    #expect(inputs.map { stage.send($0) } == [[.announceEscape], [.confirmClose(id, .escape)], [], [], [.publish(.answered(id, .escape, closes: false))], [.announceEscape]])
    #expect(stage.phase(id) == .presented)
}

@Test func cardLeavingAHiddenWindowIsGoneAtOnce() {
    let stage = Stage()
    let id = stage.show(.dialog)
    stage.send(.dismiss(id, .programmatic, animated: true))
    stage.send(.host(.init(isAttached: true, exposure: .hidden)))
    #expect(stage.phase(id) == .finished(.dismissed(.programmatic)))
}

@Test(arguments: [DismissReason.escape, .backdrop, .gesture, .outsideClick, .programmatic, .closed]) func lockedOverlayLeavesForItsOwnerAlone(_ reason: DismissReason) {
    let stage = Stage()
    let id = stage.show(overlay(.dialog) { ($0.interaction, $0.allowsInteractiveDismissal) = (.modal(), false) })
    stage.send(.dismiss(id, reason, animated: true))
    #expect(stage.phase(id) == (reason.isInteractive ? .presented : .dismissing(.dismissed(reason))))
}

@Test func overlayTakesWhatItOpenedWithIt() {
    let stage = Stage()
    let owner = stage.show(.palette)
    let (child, waiting) = (stage.show(.dialog, parent: owner), stage.show(.dialog, parent: owner))
    let grandchild = stage.show(.toast, parent: child)
    stage.send(.dismiss(owner, .programmatic, animated: true))
    let late = stage.show(.toast, parent: owner)
    #expect(stage.phases(child, waiting, grandchild, late) == Array(repeating: .finished(.ownerReleased), count: 4))
}

@Test func closedControllerRefusesWhatComesAfter() {
    let stage = Stage()
    let shown = stage.show(.dialog)
    stage.send(.invalidate)
    let late = stage.show(.toast)
    #expect(stage.phases(shown, late) == [.finished(.invalidated), .finished(.invalidated)])
    #expect(stage.send(.reserve(.init(lane: .toast, priority: 1))).isEmpty)
}

// --- [MODEL]

@Test(arguments: UInt64(0)..<200) func everyRequestEndsOnceAndNoLaneOverflows(_ seed: UInt64) {
    var random = SeededGenerator(seed: seed)
    let stage = Stage()
    let lanes = [Overlay.Lane.dialog, .toast, .hud, .floating, Overlay.Lane(id: "paced", capacity: 2, refillDelay: .milliseconds(200))]
    let steps = 0..<80
    var ids: [Overlay.Presentation.ID] = []
    steps.forEach { step in
        let id = ids.suffix(8).randomElement(using: &random) ?? unknown()
        let input: OverlaySchedule.Input =
            switch Int.random(in: 0..<12, using: &random) {
            case _ where step == steps.last: .invalidate
            case 0...4:
                .submit(
                    .init(
                        overlay(lanes.randomElement(using: &random) ?? .toast) { shown in
                            (shown.priority, shown.timeout) = (Int.random(in: 0...3, using: &random), Bool.random(using: &random) ? .milliseconds(300) : nil)
                            shown.requiresReplaced = Bool.random(using: &random)
                        }, replaces: Bool.random(using: &random) ? id : nil))
            case 5, 6: .presented(id)
            case 7, 8: .removed(id)
            case 9: .dismiss(id, .programmatic, animated: true)
            case 10: .hovered(id, Bool.random(using: &random))
            default: .host(.init(isAttached: Bool.random(using: &random), exposure: .visible(acceptsInput: true, activity: .active)))
            }
        stage.send(input)
        switch input {
        case .submit(let request): ids.append(request.id)
        default: break
        }
        let live = Dictionary(grouping: stage.schedule.entries.filter(\.isLive), by: \.overlay.lane)
        #expect(live.allSatisfy { lane, entries in entries.count <= lane.capacity }, "seed \(seed) step \(step)")
        #expect(stage.schedule.deadline.map { $0 > stage.time } != false, "seed \(seed) step \(step) wakes without moving on")
        stage.advance(by: .milliseconds(Int64.random(in: 0...150, using: &random)))
    }
    let finished = stage.ended.map(\.id)
    #expect(finished.count == ids.count && Set(finished) == Set(ids), "seed \(seed)")
}
