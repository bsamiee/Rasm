internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import Testing

@testable import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Stage {
    var schedule = OverlaySchedule()
    var time = Duration.zero
    var ended: [UUID: Overlay.EndReason] = [:]
    var shown: Set<UUID> = []

    init(isAttached: Bool = true) { _ = send(.host(.init(isAttached: isAttached, exposure: .visible(acceptsInput: true, activity: .active)))) }

    @discardableResult func send(_ input: OverlaySchedule.Input) -> [OverlaySchedule.Effect] {
        let effects = schedule.receive(input, at: time)
        ended = effects.reduce(into: ended) { ended, effect in
            switch effect {
            case .publish(.finished(let id, _, let reason)): ended[id] = reason
            case .confirmClose, .announce, .announceEscape, .publish: break
            }
        }
        shown.formUnion(schedule.entries.ids)
        return effects
    }

    func show(_ overlay: Overlay, replacing previous: UUID? = nil, parent: UUID? = nil) -> UUID {
        let id = UUID()
        send(.submit(.init(id: id, overlay, replaces: previous, parent: parent)))
        send(.presented(id))
        return id
    }

    func advance(by duration: Duration) {
        let target = time + duration
        sequence(state: ()) { _ in self.schedule.deadline.flatMap { $0 <= target ? $0 : nil } }.forEach { deadline in
            time = deadline
            send(.wake)
        }
        time = target
    }

    func phase(_ id: UUID) -> Overlay.Phase? { schedule.phase(of: id) ?? ended[id].map(Overlay.Phase.finished) }
    func phases(_ ids: UUID...) -> [Overlay.Phase?] { ids.map(phase) }
}

private func overlay(_ lane: Overlay.Lane, _ change: (inout Overlay) -> Void = { _ in }) -> Overlay { Overlay(Overlay(lane: lane), change) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ADMISSION]

@Test func replacementEndsWhenItsTargetIsGone() {
    let stage = Stage()
    let late = stage.show(.toast, replacing: UUID())
    let lenient = stage.show(overlay(.toast) { $0.requiresReplaced = false }, replacing: UUID())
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
    let high = UUID()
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
    let waiting = stage.show(.toast)
    #expect(stage.phases(shown, waiting) == [.dismissing(.replaced), .queued])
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

@Test func laterRequestOfOneKeyReplacesTheWaitingOne() {
    let stage = Stage()
    let search = overlay(.toast) { $0.debounce = .init(for: .milliseconds(200), key: "search") }
    let first = stage.show(search)
    stage.advance(by: .milliseconds(150))
    let second = stage.show(search)
    stage.advance(by: .milliseconds(199))
    #expect(stage.phases(first, second) == [.finished(.replaced), .queued])
    stage.advance(by: .milliseconds(1))
    #expect(stage.phase(second) == .presenting)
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

@Test func laneOfTheNewestSkipsItsBacklog() {
    let stage = Stage(isAttached: false)
    let lane = Overlay.Lane(id: "latest", arrival: .replacesOldest)
    let ids = (0..<4).map { _ in stage.show(overlay(lane)) }
    stage.send(.host(.init(isAttached: true, exposure: .visible(acceptsInput: true, activity: .active))))
    #expect(ids.map(stage.phase) == [.finished(.replaced), .finished(.replaced), .finished(.replaced), .presenting])
    #expect(stage.shown == [ids[3]])
}

@Test(arguments: [
    (Overlay.Extent.frontmost, [Overlay.Phase.presented, .dismissing(.dismissed(.programmatic)), .presenting]),
    (.presented, [.dismissing(.dismissed(.programmatic)), .dismissing(.dismissed(.programmatic)), .presenting]),
    (.everything, [.dismissing(.dismissed(.programmatic)), .dismissing(.dismissed(.programmatic)), .finished(.dismissed(.programmatic))])
]) func dismissalReachesItsExtentAlone(_ extent: Overlay.Extent, phases: [Overlay.Phase]) {
    let stage = Stage()
    let lane = Overlay.Lane(id: "pair", capacity: 2)
    let ids = (0..<3).map { _ in stage.show(overlay(lane)) }
    stage.send(.dismissAll(extent, in: lane.id, animated: true))
    #expect(ids.map(stage.phase) == phases)
}

@Test func dismissalOfOneLaneLeavesTheOthers() {
    let stage = Stage()
    let (toast, dialog) = (stage.show(.toast), stage.show(.dialog))
    stage.send(.dismissAll(.everything, in: Overlay.Lane.toast.id, animated: true))
    #expect(stage.phases(toast, dialog) == [.dismissing(.dismissed(.programmatic)), .presented])
}

// --- [READING]

@Test func pointerOverOneCardHoldsEveryCardOfItsStack() {
    let stage = Stage()
    let timed = Overlay(.toast) { $0.timeout = .seconds(4) }
    let (lower, upper) = (stage.show(timed), stage.show(timed))
    stage.advance(by: .seconds(3))
    stage.send(.hovered(lower, true))
    stage.advance(by: .seconds(10))
    #expect(stage.phases(lower, upper) == [.presented, .presented])
    stage.send(.hovered(lower, false))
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

@Test func announcementWaitsUntilTheDialogAboveIsGone() {
    let stage = Stage()
    let dialog = stage.show(.dialog)
    let toast = UUID()
    stage.send(.submit(.init(id: toast, Overlay(.toast) { $0.announcement = "Saved" })))
    let covered = stage.send(.presented(toast))
    let uncovered = stage.send(.dismiss(dialog, .programmatic, animated: true))
    #expect(!covered.contains(.announce("Saved")))
    #expect(uncovered.contains(.announce("Saved")))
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
    stage.send(.dismiss(owner, .programmatic, animated: true))
    #expect(stage.phases(child, waiting) == [.finished(.ownerReleased), .finished(.ownerReleased)])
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
    var (ids, finished): ([UUID], [UUID]) = ([], [])
    (0..<80).forEach { step in
        let id = ids.suffix(8).randomElement(using: &random) ?? UUID()
        let input: OverlaySchedule.Input =
            switch Int.random(in: 0..<12, using: &random) {
            case 0...4:
                .submit(
                    .init(
                        overlay(lanes.randomElement(using: &random) ?? .toast) {
                            ($0.priority, $0.timeout) = (Int.random(in: 0...3, using: &random), Bool.random(using: &random) ? .milliseconds(300) : nil)
                            $0.requiresReplaced = Bool.random(using: &random)
                        }, replaces: Bool.random(using: &random) ? id : nil))
            case 5, 6: .presented(id)
            case 7, 8: .removed(id)
            case 9: .dismiss(id, .programmatic, animated: true)
            case 10: .hovered(id, Bool.random(using: &random))
            default: .host(.init(isAttached: Bool.random(using: &random), exposure: .visible(acceptsInput: true, activity: .active)))
            }
        let effects = stage.send(step == 79 ? .invalidate : input)
        switch input {
        case .submit(let request) where step < 79: ids.append(request.id)
        default: break
        }
        finished += effects.compactMap { effect in
            switch effect {
            case .publish(.finished(let id, _, _)): id
            case .confirmClose, .announce, .announceEscape, .publish: nil
            }
        }
        let live = Dictionary(grouping: stage.schedule.entries.filter(\.isLive), by: \.overlay.lane)
        #expect(live.allSatisfy { lane, entries in entries.count <= lane.capacity }, "seed \(seed) step \(step)")
        #expect(stage.schedule.deadline.map { $0 > stage.time } != false, "seed \(seed) step \(step) wakes without moving on")
        stage.advance(by: .milliseconds(Int64.random(in: 0...150, using: &random)))
        finished += ids.filter { stage.ended[$0] != nil && !finished.contains($0) }
    }
    #expect(finished.count == ids.count && Set(finished) == Set(ids), "seed \(seed)")
}
