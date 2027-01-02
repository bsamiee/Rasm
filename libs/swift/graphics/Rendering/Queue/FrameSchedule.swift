internal import Concurrency
internal import DequeModule
package import Dispatch
internal import Encoding
package import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Synchronization
package import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package final class FrameSchedule: Sendable {
    @MemberwiseInit(.package) package struct Feedback: Sendable {
        package let start: TimeInterval
        package let end: TimeInterval
        package let error: NSError?
        package var occupied: TimeInterval = 0
    }

    struct Fault: Sendable {
        let first: GPUCommitMetrics.ID
        let failure: RenderingError
        let reason: GPUFault

        var isRecoverable: Bool {
            switch reason {
            case .displaced, .outOfMemory, .timedOut, .invalidAccess: true
            case .internal, .refused: false
            }
        }

        func joined(by other: Self) -> Self {
            let cause = other.reason > reason ? other : self
            return Self(first: min(first, other.first), failure: cause.failure, reason: cause.reason)
        }
    }

    private struct Frame: Sendable {
        enum Response: Sendable {
            case acknowledged
            case landed(Feedback)
        }

        let slot: Int
        let retire: @Sendable () -> Void
        var isPublished: Bool
        var answer: (@Sendable (Result<Feedback, RenderingError>) -> Void)?
        var response: Response?

        func outcome(for id: GPUCommitMetrics.ID, after fault: Fault?) -> Result<Feedback, RenderingError>? {
            switch response {
            case .landed(let feedback)? where isPublished:
                let failure = feedback.error.map { error in RenderingError.submissionFailed(id, error) } ?? fault.flatMap { fault in id > fault.first ? .ringFaulted(fault.first) : nil }
                return failure.map(Result.failure) ?? .success(feedback)
            default: return nil
            }
        }
    }

    private struct State {
        var free: Deque<Int>
        var waiting: Deque<Deferred<Int, RenderingError>> = []
        var frames: OrderedDictionary<GPUCommitMetrics.ID, Frame> = [:]
        var last: GPUCommitMetrics.ID = 0
        var completed: GPUCommitMetrics.ID = 0
        var deadline: QueueDeadline<GPUCommitMetrics.ID>
        var draining: Deferred<Void, RenderingError>?
        var retirement: Deferred<Void, RenderingError>?
        var isWatched = false
        var overdue: RenderingError?
        var fault: Fault?
        var retiring = 0

        var isIdle: Bool { frames.isEmpty && retiring == 0 }
        var next: GPUCommitMetrics.ID { last + 1 }

        func check() throws(RenderingError) { try (overdue ?? fault.map { fault in .ringFaulted(fault.first) })?.raise() }

        mutating func abandon(_ id: GPUCommitMetrics.ID) -> @Sendable () -> Void {
            retiring += 1
            let failure = RenderingError.renderTimedOut(deadline.limit)
            let pending = frames.keys.filter { $0 >= id }
            let lost = pending.map { id in (id, frames[id]?.answer.take()) }
            let refused = exchange(&waiting, with: [])
            let drain = draining.take()
            let timeout = Fault(first: id, failure: failure, reason: .timedOut)
            (overdue, fault) = (failure, fault?.joined(by: timeout) ?? timeout)
            return {
                lost.forEach { lost, answer in answer?(.failure(lost == id ? failure : .ringFaulted(id))) }
                refused.forEach { waiter in waiter.resolve(with: .failure(failure)) }
                drain?.resolve(with: .failure(failure))
            }
        }

        mutating func join(_ interval: WritableKeyPath<Self, Deferred<Void, RenderingError>?>) -> Deferred<Void, RenderingError>? {
            self[keyPath: interval] = self[keyPath: interval] ?? (isIdle ? nil : Deferred())
            return self[keyPath: interval]
        }

        mutating func ready(after retired: Int) -> [(frame: Frame, outcome: Result<Feedback, RenderingError>)] {
            retiring -= retired
            var ready: [(frame: Frame, outcome: Result<Feedback, RenderingError>)] = []
            while retiring == 0, let (id, frame) = frames.elements.dropFirst(ready.count).first, let outcome = frame.outcome(for: id, after: fault) {
                ready.append((frame, outcome))
                completed = id
            }
            retiring += ready.count
            frames.removeFirst(ready.count)
            return ready
        }
    }

    private let alarm: Worker<(SuspendingClock.Instant, @Sendable () -> Void)>?
    private let access: GPUAccess
    private let returnsOnCancellation: Bool
    private let state: Mutex<State>

    package init(depth: Int, limit: Duration, access: GPUAccess = .process, returnsOnCancellation: Bool = false) {
        self.access = access
        alarm =
            access.scheduler.after == nil
            ? Worker(priority: .high) { deadline, fire in
                do { try await SuspendingClock().sleep(until: deadline) } catch { return }
                fire()
            } : nil
        self.returnsOnCancellation = returnsOnCancellation
        state = Mutex(State(free: Deque(0..<depth), deadline: QueueDeadline(limit: limit)))
    }

    var inFlightCount: Int { state.withLock { held in held.frames.count } }
    var nextSubmission: (id: UInt64, completed: UInt64) { state.withLock { held in (held.next.rawValue, held.completed.rawValue) } }
    var fault: Fault? { state.withLock(\.fault) }
    var freeSlots: [Int] { state.withLock { held in Array(held.free) } }

    // --- [SLOTS] -----------------------------------------------------------------------

    private func admit<Value: Sendable>(_ take: (inout State) -> Value) throws(RenderingError) -> Value {
        try RenderingError.checkCancellation()
        try access.check()
        return try state.withLock { held throws(RenderingError) in
            try held.check()
            return take(&held)
        }
    }

    func tryAcquire(or waiter: @autoclosure () -> Deferred<Int, RenderingError>? = nil) throws(RenderingError) -> Int? {
        try admit { held in
            switch held.free.popFirst() {
            case let slot?: return slot
            case nil:
                held.waiting.append(contentsOf: waiter().map { [$0] } ?? [])
                return nil
            }
        }
    }

    func acquire() async throws(RenderingError) -> Int {
        lazy var waiter = Deferred<Int, RenderingError>()
        switch try tryAcquire(or: waiter) {
        case let slot?: return slot
        case nil: ()
        }
        switch await waiter.outcome() {
        case let outcome?: return try outcome.get()
        case nil:
            state.withLock { held in held.waiting.firstIndex { $0 === waiter }.map { held.waiting.remove(at: $0) } }?.resolve(with: .failure(.cancelled))
            switch await waiter.wait() {
            case .success(let slot): release(slot)
            case .failure: ()
            }
            throw .cancelled
        }
    }

    func release(_ slot: Int) {
        state.withLock { held -> Deferred<Int, RenderingError>? in
            switch held.waiting.popFirst() {
            case let waiter?: return waiter
            case nil:
                held.free.append(slot)
                return nil
            }
        }?.resolve(slot)
    }

    // --- [FRAMES] ----------------------------------------------------------------------

    func begin(
        on slot: Int, publishing: Bool = false, answer: @escaping @Sendable (GPUCommitMetrics.ID, Result<Feedback, RenderingError>) -> Void, signal: @escaping @Sendable () -> Void = {},
        retire: @escaping @Sendable () -> Void = {}
    ) throws(RenderingError) -> GPUCommitMetrics.ID {
        do throws(RenderingError) {
            let (id, start) = try admit { held in
                let id = held.next
                held.last = id
                held.deadline.added(id, at: access.scheduler.elapsed())
                let settle: @Sendable (Result<Feedback, RenderingError>) -> Void = { outcome in
                    answer(id, outcome)
                    signal()
                }
                held.frames[id] = Frame(slot: slot, retire: retire, isPublished: !publishing, answer: settle)
                return (id, exchange(&held.isWatched, with: true) ? nil : watch(after: held.deadline.limit))
            }
            start?()
            return id
        } catch {
            retire()
            throw error
        }
    }

    func published(_ id: GPUCommitMetrics.ID) {
        state.withLock { held in held.frames[id]?.isPublished = true }
        retireReady()
    }

    func complete(_ id: GPUCommitMetrics.ID, with response: @autoclosure () -> Feedback) {
        let receive = state.withLock { held -> ((Feedback) -> Void)? in
            switch held.frames[id] {
            case let frame? where frame.response == nil:
                let now = access.scheduler.elapsed()
                held.frames[id]?.response = .acknowledged
                var lost = expire(&held, at: now)
                held.deadline.completed(id, at: now)
                return { [self] feedback in
                    land(feedback, for: id, at: now)
                    retireReady(abandoning: lost.take())
                }
            default: return nil
            }
        }
        receive?(response())
    }

    private func land(_ feedback: Feedback, for id: GPUCommitMetrics.ID, at arrival: Duration) {
        let fault = feedback.error.map { error in Fault(first: id, failure: .submissionFailed(id, error), reason: GPUFault(error)) }
        let refused = state.withLock { held -> Deque<Deferred<Int, RenderingError>> in
            held.frames[id]?.response = .landed(feedback)
            let earlier = held.fault?.reason
            let resumed = held.overdue != nil && held.deadline.verdict(at: arrival) == .idle
            held.overdue = resumed ? nil : held.overdue
            switch fault {
            case let fault?: held.fault = held.fault?.joined(by: fault) ?? fault
            case nil where !resumed: return []
            case nil: break
            }
            access.record(fault, following: earlier, for: self, overdue: held.overdue, at: arrival)
            return fault == nil ? [] : exchange(&held.waiting, with: [])
        }
        refused.forEach { waiter in waiter.resolve(with: .failure(.ringFaulted(id))) }
    }

    // --- [DEADLINE] --------------------------------------------------------------------

    private func watch(after delay: Duration) -> @Sendable () -> Void {
        { [weak self] in
            let fire: @Sendable () -> Void = { [weak self] in self?.checkDeadline() }
            self?.access.scheduler.after?(delay, fire)
            self?.alarm?.yield((.now.advanced(by: delay), fire))
        }
    }

    private func expire(_ held: inout State, at now: Duration) -> (@Sendable () -> Void)? {
        switch (held.overdue, held.deadline.verdict(at: now)) {
        case (nil, .overdue(let id)):
            let known = held.fault?.reason
            let lost = held.abandon(id)
            access.record(held.fault, following: known, for: self, overdue: held.overdue, at: now)
            return lost
        default: return nil
        }
    }

    private func checkDeadline() {
        let action = state.withLock { held -> (() -> Void)? in
            let now = access.scheduler.elapsed()
            switch (held.overdue, held.deadline.verdict(at: now)) {
            case (nil, .waiting(let remaining)): return watch(after: remaining)
            case (nil, .overdue):
                held.isWatched = false
                var lost = expire(&held, at: now)
                return { [self] in retireReady(abandoning: lost.take()) }
            default:
                held.isWatched = false
                return nil
            }
        }
        action?()
    }

    // --- [RETIREMENT] ------------------------------------------------------------------

    private func retireReady(abandoning lost: consuming (@Sendable () -> Void)? = nil) {
        var retired =
            (consume lost).map { abandon in
                abandon()
                return 1
            } ?? 0
        var drain: Deferred<Void, RenderingError>?
        var retirement: Deferred<Void, RenderingError>?
        while case let ready = state.withLock({ held in
            let batch = held.ready(after: retired)
            drain = batch.isEmpty && (held.isIdle || held.fault?.isRecoverable == false) ? held.draining.take() : nil
            retirement = held.isIdle ? held.retirement.take() : nil
            return batch
        }), !ready.isEmpty {
            retired = ready.count
            ready.forEach { frame, outcome in
                frame.answer?(outcome)
                frame.retire()
                release(frame.slot)
            }
        }
        drain?.resolve()
        retirement?.resolve()
    }

    var retirement: Deferred<Void, RenderingError>? { state.withLock { held in held.join(\.retirement) } }

    func waitForRetirement() async throws(RenderingError) {
        try RenderingError.checkCancellation()
        try await retirement?.value()
    }

    // --- [OTHER_QUEUES] ----------------------------------------------------------------

    package func run(_ start: (@escaping @Sendable (Feedback) -> Void) throws(RenderingError) -> Void) async throws(RenderingError) {
        try await settled()
        _ = try clearFault()
        let slot = try await acquire()
        let answer = Deferred<Feedback, RenderingError>()
        let id = try Result { () throws(RenderingError) in try begin(on: slot, answer: { _, outcome in answer.resolve(with: outcome) }) }.mapError { error in
            release(slot)
            return error
        }.get()
        do throws(RenderingError) { try start { [self] feedback in complete(id, with: feedback) } } catch {
            complete(id, with: .unmeasured)
            throw error
        }
        _ = try await returnsOnCancellation ? answer.value() : answer.wait().get()
    }

    package func value<Value: Sendable>(_ start: (@escaping @Sendable (Result<Value, RenderingError>) -> Void) throws(RenderingError) -> Void) async throws(RenderingError) -> Value {
        let result = Deferred<Value, RenderingError>()
        try await run { finish throws(RenderingError) in try start { outcome in (result.resolve(with: outcome) ? finish : nil)?(.unmeasured) } }
        return try await result.wait().get()
    }

    package func run<Value: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await value { answer in queue.async { answer(Result(catching: work)) } }
    }

    // --- [RECOVERY] --------------------------------------------------------------------

    func settled() async throws(RenderingError) {
        try RenderingError.checkCancellation()
        switch fault {
        case let fault? where fault.isRecoverable: try await drained()
        case .some, nil: ()
        }
    }

    func drained() async throws(RenderingError) {
        let (overdue, draining) = state.withLock { held in (held.overdue, held.overdue == nil && held.fault?.isRecoverable != false ? held.join(\.draining) : nil) }
        try overdue?.raise()
        try await draining?.value()
    }

    func waitingForMemory<Value: Sendable>(attempts: Int, _ submit: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        func attempt() async throws(RenderingError) -> (idle: GPUCommitMetrics.ID?, sent: Result<Value, RenderingError>) {
            try RenderingError.checkCancellation()
            return (state.withLock { held in held.isIdle ? held.completed : nil }, await Result(catching: submit))
        }
        var remaining = attempts
        var prior = try await attempt()
        while case .failure(.unmet(.workingSet)) = prior.sent, remaining > 0, state.withLock({ held in !held.isIdle || held.completed != prior.idle }) {
            remaining -= 1
            try await drained()
            try state.withLock { held throws(RenderingError) in try held.check() }
            prior = try await attempt()
        }
        return try prior.sent.get()
    }

    func clearFault() throws(RenderingError) -> Bool {
        try access.check()
        return try state.withLock { held throws(RenderingError) in
            switch held.fault {
            case nil: return false
            case let fault? where !fault.isRecoverable: throw fault.failure
            case let fault? where !held.isIdle: throw .ringFaulted(fault.first)
            case .some:
                held.fault = nil
                return true
            }
        }
    }
}

extension FrameSchedule.Feedback { static let unmeasured = Self(start: 0, end: 0, error: nil) }
