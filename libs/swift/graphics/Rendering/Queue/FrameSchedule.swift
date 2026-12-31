internal import Concurrency
internal import DequeModule
package import Dispatch
internal import Encoding
package import Foundation
internal import MemberwiseInit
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
        let id: GPUCommitMetrics.ID
        let slot: Int
        let retire: @Sendable () -> Void
        var isPublished: Bool
        var answer: (@Sendable (Result<Feedback, RenderingError>) -> Void)?
        var feedback: Feedback?

        func outcome(after fault: Fault?) -> Result<Feedback, RenderingError> {
            let failure = feedback?.error.map { error in RenderingError.submissionFailed(id, error) } ?? fault.flatMap { fault in id > fault.first ? .ringFaulted(fault.first) : nil }
            return failure.map(Result.failure) ?? .success(feedback ?? .unmeasured)
        }
    }

    private struct Slots {
        private(set) var free: Deque<Int>
        private var waiting: Deque<Deferred<Int, RenderingError>> = []

        init(depth: Int) { free = Deque(0..<depth) }

        mutating func take(or waiter: Deferred<Int, RenderingError>?) -> Int? {
            let slot = free.popFirst()
            waiting.append(contentsOf: [slot == nil ? waiter : nil].compactMap(\.self))
            return slot
        }

        mutating func give(_ slot: Int) -> Deferred<Int, RenderingError>? {
            let waiter = waiting.popFirst()
            free.append(contentsOf: waiter == nil ? [slot] : [])
            return waiter
        }

        mutating func withdraw(_ waiter: Deferred<Int, RenderingError>) -> Deferred<Int, RenderingError>? {
            waiting.firstIndex { queued in queued === waiter }.map { index in waiting.remove(at: index) }
        }

        mutating func refuse() -> Deque<Deferred<Int, RenderingError>> { exchange(&waiting, with: []) }
    }

    private struct State {
        var slots: Slots
        var frames: Deque<Frame> = []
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
            let failure = RenderingError.renderTimedOut(deadline.limit)
            let pending = frames.indices.filter { index in frames[index].id >= id }
            let lost = pending.map { index in (frames[index].id, frames[index].answer.take()) }
            let refused = slots.refuse()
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

        mutating func watch() -> Duration? { exchange(&isWatched, with: true) ? nil : deadline.limit }

        mutating func ready(after retired: Int) -> [(frame: Frame, outcome: Result<Feedback, RenderingError>)] {
            retiring -= retired
            let ready = frames.prefix { frame in retiring == 0 && frame.isPublished && frame.feedback != nil }.map { frame in (frame, frame.outcome(after: fault)) }
            completed = ready.last?.0.id ?? completed
            retiring += ready.count
            frames.removeFirst(ready.count)
            return ready
        }
    }

    private let access: GPUAccess
    private let returnsOnCancellation: Bool
    private let state: Mutex<State>

    package init(depth: Int, limit: Duration, access: GPUAccess = .process, returnsOnCancellation: Bool = false) {
        self.access = access
        self.returnsOnCancellation = returnsOnCancellation
        state = Mutex(State(slots: Slots(depth: depth), deadline: QueueDeadline(limit: limit)))
    }

    var inFlightCount: Int { state.withLock { held in held.frames.count } }
    var completedThrough: GPUCommitMetrics.ID { state.withLock(\.completed) }
    var nextSubmission: (id: UInt64, completed: UInt64) { state.withLock { held in (held.next.rawValue, held.completed.rawValue) } }
    var fault: Fault? { state.withLock(\.fault) }
    var freeSlots: [Int] { state.withLock { held in Array(held.slots.free) } }

    // --- [SLOTS]

    func tryAcquire(or waiter: Deferred<Int, RenderingError>? = nil) throws(RenderingError) -> Int? {
        try access.check()
        return try state.withLock { held throws(RenderingError) in
            try held.check()
            return held.slots.take(or: waiter)
        }
    }

    func acquire() async throws(RenderingError) -> Int {
        try RenderingError.checkCancellation()
        let waiter = Deferred<Int, RenderingError>()
        switch try tryAcquire(or: waiter) {
        case let slot?: return slot
        case nil: ()
        }
        switch await waiter.outcome() {
        case let outcome?: return try outcome.get()
        case nil:
            state.withLock { held in held.slots.withdraw(waiter) }?.resolve(with: .failure(.cancelled))
            switch await waiter.wait() {
            case .success(let slot): release(slot)
            case .failure: ()
            }
            throw .cancelled
        }
    }

    func release(_ slot: Int) { state.withLock { held in held.slots.give(slot) }?.resolve(slot) }

    // --- [FRAMES]

    func begin(
        on slot: Int, publishing: Bool = false, answer: @escaping @Sendable (GPUCommitMetrics.ID, Result<Feedback, RenderingError>) -> Void, signal: @escaping @Sendable () -> Void = {},
        retire: @escaping @Sendable () -> Void = {}
    ) throws(RenderingError) -> GPUCommitMetrics.ID {
        let begun = Result { () throws(RenderingError) in
            try access.check()
            return try state.withLock { held throws(RenderingError) in
                try held.check()
                let id = held.next
                held.last = id
                held.deadline.added(id, at: access.scheduler.elapsed())
                let settle: @Sendable (Result<Feedback, RenderingError>) -> Void = { outcome in
                    answer(id, outcome)
                    signal()
                }
                held.frames.append(Frame(id: id, slot: slot, retire: retire, isPublished: !publishing, answer: settle))
                return (id: id, limit: held.watch())
            }
        }.mapError { error in
            retire()
            return error
        }
        let (id, limit) = try begun.get()
        watch(after: limit)
        return id
    }

    func published(_ id: GPUCommitMetrics.ID) {
        state.withLock { held in held.frames.firstIndex { frame in frame.id == id }.map { index in held.frames[index].isPublished = true } }
        retireReady()
    }

    func complete(_ id: GPUCommitMetrics.ID, with response: @autoclosure () -> Feedback) {
        state.withLock { held in
            held.frames.firstIndex { frame in frame.id == id && frame.feedback == nil }.map { index -> @Sendable () -> Void in
                let now = access.scheduler.elapsed()
                let lost = expire(&held, at: now)
                let feedback = response()
                let fault = feedback.error.map { error in Fault(first: id, failure: .submissionFailed(id, error), reason: GPUFault(error)) }
                let known = held.fault?.reason
                held.deadline.completed(id, at: now)
                held.fault = held.fault.map { earlier in fault.map(earlier.joined(by:)) ?? earlier } ?? fault
                held.frames[index].feedback = feedback
                held.overdue = held.deadline.verdict(at: now) == .idle ? nil : held.overdue
                access.record(fault, following: known, for: self, overdue: held.overdue, at: now)
                let refused = fault == nil ? [] : held.slots.refuse()
                return {
                    lost?()
                    refused.forEach { waiter in waiter.resolve(with: .failure(.ringFaulted(id))) }
                }
            }
        }?()
        retireReady()
    }

    // --- [DEADLINE]

    private func watch(after delay: Duration?) { delay.map { delay in access.scheduler.after(delay) { [weak self] in self?.checkDeadline() } } }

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
        let (remaining, lost) = state.withLock { held -> (Duration?, (@Sendable () -> Void)?) in
            let now = access.scheduler.elapsed()
            let lost = expire(&held, at: now)
            switch (held.overdue, held.deadline.verdict(at: now)) {
            case (nil, .waiting(let remaining)): return (remaining, lost)
            default:
                held.isWatched = false
                return (nil, lost)
            }
        }
        watch(after: remaining)
        lost?()
    }

    // --- [RETIREMENT]

    private func retireReady() {
        var retired = 0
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

    func waitForRetirement() async throws(RenderingError) {
        try RenderingError.checkCancellation()
        try await state.withLock { held in held.join(\.retirement) }?.value()
    }

    // --- [OTHER_QUEUES]

    package func run(_ start: (@escaping @Sendable (Feedback) -> Void) throws(RenderingError) -> Void) async throws(RenderingError) {
        try await settled()
        _ = try clearFault()
        let slot = try await acquire()
        let answer = Deferred<Feedback, RenderingError>()
        let id = try Result { () throws(RenderingError) in
            try RenderingError.checkCancellation()
            return try begin(on: slot, answer: { _, outcome in answer.resolve(with: outcome) })
        }.mapError { error in
            release(slot)
            return error
        }.get()
        try Result { () throws(RenderingError) in try start { [self] feedback in complete(id, with: feedback) } }.mapError { error in
            complete(id, with: .unmeasured)
            return error
        }.get()
        _ = try await returnsOnCancellation ? answer.value() : answer.wait().get()
    }

    package func value<Value: Sendable>(_ start: (@escaping @Sendable (Result<Value, RenderingError>) -> Void) throws(RenderingError) -> Void) async throws(RenderingError) -> Value {
        let result = Deferred<Value, RenderingError>()
        try await run { finish throws(RenderingError) in
            try start { outcome in
                finish(.unmeasured)
                result.resolve(with: outcome)
            }
        }
        return try await result.wait().get()
    }

    package func run<Value: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await value { answer in queue.async { answer(Result(catching: work)) } }
    }

    // --- [RECOVERY]

    func settled() async throws(RenderingError) {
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
        let ended = completedThrough
        do throws(RenderingError) { return try await submit() } catch .unmet(.workingSet) where attempts > 0 && returnsMemory(since: ended) {
            try await drained()
            return try await waitingForMemory(attempts: attempts - 1, submit)
        }
    }

    private func returnsMemory(since ended: GPUCommitMetrics.ID) -> Bool { state.withLock { held in !held.isIdle || held.completed != ended } }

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
