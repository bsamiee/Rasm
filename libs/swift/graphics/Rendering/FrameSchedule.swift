internal import Concurrency
internal import DequeModule
package import Dispatch
package import Foundation
internal import Synchronization
package import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package final class FrameSchedule: Sendable {
    package struct Feedback: Sendable {
        let start: TimeInterval
        let end: TimeInterval
        let error: NSError?

        package init(start: TimeInterval, end: TimeInterval, error: NSError?) { (self.start, self.end, self.error) = (start, end, error) }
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
        var answer: (@Sendable (Result<Feedback, RenderingError>) -> Void)?
        var feedback: Feedback?

        func outcome(after fault: Fault?) -> Result<Feedback, RenderingError>? {
            feedback.map { feedback in
                let failure = feedback.error.map { RenderingError.submissionFailed(id, $0) } ?? fault.flatMap { id > $0.first ? .ringFaulted($0.first) : nil }
                return failure.map(Result.failure) ?? .success(feedback)
            }
        }
    }

    private struct Abandonment {
        let id: GPUCommitMetrics.ID
        let failure: RenderingError
        let frames: Deque<Frame>
        let waiting: Deque<Deferred<Int, RenderingError>>
        let draining: Deferred<Void, RenderingError>?
    }

    private struct State {
        var free: Deque<Int>
        var waiting: Deque<Deferred<Int, RenderingError>> = []
        var frames: Deque<Frame> = []
        var last: GPUCommitMetrics.ID = 0
        var completed: GPUCommitMetrics.ID = 0
        var deadline: QueueDeadline<GPUCommitMetrics.ID>
        var draining: Deferred<Void, RenderingError>?
        var isWatched = false
        var overdue: RenderingError?
        var fault: Fault?
        var retiring = 0

        var isIdle: Bool { frames.isEmpty && retiring == 0 }

        func check() throws(RenderingError) {
            switch (overdue, fault) {
            case (let overdue?, _): throw overdue
            case (nil, let fault?): throw .ringFaulted(fault.first)
            case (nil, nil): ()
            }
        }

        mutating func take(or waiter: Deferred<Int, RenderingError>? = nil) -> Int? {
            let slot = free.popFirst()
            waiting.append(contentsOf: slot == nil ? [waiter].compactMap(\.self) : [])
            return slot
        }

        mutating func abandon(_ id: GPUCommitMetrics.ID) -> Abandonment {
            let failure = RenderingError.renderTimedOut(deadline.limit)
            let lost = Abandonment(id: id, failure: failure, frames: frames, waiting: exchange(&waiting, with: []), draining: draining.take())
            overdue = failure
            let timeout = Fault(first: id, failure: failure, reason: .timedOut)
            fault = fault?.joined(by: timeout) ?? timeout
            frames.indices.forEach { frames[$0].answer = nil }
            return lost
        }

        mutating func drain() -> Deferred<Void, RenderingError>? {
            draining = draining ?? (isIdle ? nil : Deferred())
            return draining
        }

        mutating func watch() -> Bool { !exchange(&isWatched, with: true) }

        mutating func retired() -> [(frame: Frame, outcome: Result<Feedback, RenderingError>)] {
            let finished = frames.prefix { $0.feedback != nil }
            completed = finished.last?.id ?? completed
            retiring += finished.count
            defer { frames.removeFirst(finished.count) }
            return finished.compactMap { frame in frame.outcome(after: fault).map { (frame, $0) } }
        }
    }

    private let access: GPUAccess
    private let state: Mutex<State>

    package init(depth: Int, limit: Duration, access: GPUAccess) {
        self.access = access
        state = Mutex(State(free: Deque(0..<depth), deadline: QueueDeadline(limit: limit)))
    }

    var inFlightCount: Int { state.withLock { $0.frames.count } }
    var completedThrough: GPUCommitMetrics.ID { state.withLock(\.completed) }
    var fault: Fault? { state.withLock(\.fault) }

    // --- [SLOTS]

    func tryAcquire() throws(RenderingError) -> Int? {
        try access.check()
        return try state.withLock { held throws(RenderingError) in
            try held.check()
            return held.take()
        }
    }

    package func acquire() async throws(RenderingError) -> Int {
        try RenderingError.checkCancellation()
        try access.check()
        let waiter = Deferred<Int, RenderingError>()
        let free = try state.withLock { held throws(RenderingError) in
            try held.check()
            return held.take(or: waiter)
        }
        return switch free {
        case let slot?: slot
        case nil: try await granted(waiter)
        }
    }

    private func granted(_ waiter: Deferred<Int, RenderingError>) async throws(RenderingError) -> Int {
        switch await waiter.outcome() {
        case let outcome?: return try outcome.get()
        case nil:
            state.withLock { held in held.waiting.removeAll { $0 === waiter } }
            waiter.resolve(with: .failure(.cancelled))
            switch await withTaskCancellationShield(operation: { await waiter.outcome() }) {
            case .success(let slot)?: release(slot)
            case .failure?, nil: ()
            }
            throw .cancelled
        }
    }

    package func release(_ slot: Int) {
        let waiter = state.withLock { held in
            let waiter = held.waiting.popFirst()
            held.free.append(contentsOf: waiter == nil ? [slot] : [])
            return waiter
        }
        switch waiter {
        case let waiter? where !waiter.resolve(slot): release(slot)
        default: ()
        }
    }

    // --- [FRAMES]

    package func begin(
        on slot: Int, answer: @escaping @Sendable (GPUCommitMetrics.ID, Result<Feedback, RenderingError>) -> Void, signal: @escaping @Sendable () -> Void = {},
        retire: @escaping @Sendable () -> Void = {}
    ) throws(RenderingError) -> GPUCommitMetrics.ID {
        do {
            try access.check()
            let now = access.scheduler.elapsed()
            let (id, limit) = try state.withLock { held throws(RenderingError) in
                try held.check()
                held.last += 1
                let id = held.last
                held.deadline.added(id, at: now)
                let settle: @Sendable (Result<Feedback, RenderingError>) -> Void = { outcome in
                    answer(id, outcome)
                    signal()
                }
                held.frames.append(Frame(id: id, slot: slot, retire: retire, answer: settle))
                return (id, held.watch() ? held.deadline.limit : nil)
            }
            watch(after: limit)
            return id
        } catch {
            retire()
            throw error
        }
    }

    package func complete(_ id: GPUCommitMetrics.ID, with feedback: Feedback) {
        let fault = feedback.error.map { Fault(first: id, failure: .submissionFailed(id, $0), reason: GPUFault($0)) }
        let now = access.scheduler.elapsed()
        let (refused, retired) = state.withLock { held in
            let known = held.fault?.reason
            held.deadline.completed(id, at: now)
            held.fault = held.fault.map { earlier in fault.map(earlier.joined(by:)) ?? earlier } ?? fault
            held.frames.indices.filter { held.frames[$0].id == id }.forEach { held.frames[$0].feedback = feedback }
            let retired = held.retired()
            held.overdue = held.frames.isEmpty ? nil : held.overdue
            access.record(fault, following: known, for: self, overdue: held.overdue, at: now)
            return (fault.map { _ in exchange(&held.waiting, with: []) } ?? [], retired)
        }
        retired.forEach { $0.frame.retire() }
        refused.forEach { $0.resolve(with: .failure(.ringFaulted(id))) }
        retired.forEach { frame, outcome in
            frame.answer?(outcome)
            release(frame.slot)
        }
        state.withLock { held in
            held.retiring -= retired.count
            return held.isIdle || held.fault?.isRecoverable == false ? held.draining.take() : nil
        }?.resolve()
    }

    // --- [DEADLINE]

    private func watch(after delay: Duration?) {
        switch delay {
        case let delay?: access.scheduler.after(delay) { [weak self] in self?.checkDeadline() }
        case nil: ()
        }
    }

    private func checkDeadline() {
        let now = access.scheduler.elapsed()
        let (remaining, abandonment) = state.withLock { held -> (Duration?, Abandonment?) in
            held.isWatched = false
            switch held.deadline.verdict(at: now) {
            case .idle: return (nil, nil)
            case .waiting(let remaining):
                held.isWatched = true
                return (remaining, nil)
            case .overdue(let id):
                let known = held.fault?.reason
                let lost = held.abandon(id)
                access.record(held.fault, following: known, for: self, overdue: held.overdue, at: now)
                return (nil, lost)
            }
        }
        watch(after: remaining)
        switch abandonment {
        case let lost?:
            lost.frames.forEach { frame in frame.answer?(.failure(frame.id == lost.id ? lost.failure : .ringFaulted(lost.id))) }
            lost.waiting.forEach { $0.resolve(with: .failure(lost.failure)) }
            lost.draining?.resolve(with: .failure(lost.failure))
        case nil: ()
        }
    }

    // --- [BLOCKING_WORK]

    package func run<Value: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try await settled()
        _ = try clearFault()
        let slot = try await acquire()
        let result = Deferred<Value, RenderingError>()
        let answer = Deferred<Feedback, RenderingError>()
        do {
            let id = try begin(on: slot, answer: { _, outcome in answer.resolve(with: outcome) })
            queue.async { [self] in
                let outcome = Result(catching: work)
                complete(id, with: Feedback(start: 0, end: 0, error: nil))
                result.resolve(with: outcome)
            }
        } catch {
            release(slot)
            throw error
        }
        return try await withTaskCancellationShield { () async throws(RenderingError) in
            _ = try await answer.value()
            return try await result.value()
        }
    }

    // --- [RECOVERY]

    package func settled() async throws(RenderingError) {
        switch fault?.isRecoverable {
        case true?: try await drained()
        case false?, nil: ()
        }
    }

    func drained() async throws(RenderingError) {
        let (overdue, draining) = state.withLock { held in (held.overdue, held.drain()) }
        switch overdue {
        case let overdue?: throw overdue
        case nil: try await draining?.value()
        }
    }

    func waitingForMemory<Value: Sendable>(attempts: Int, _ submit: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        let ended = completedThrough
        do throws(RenderingError) { return try await submit() } catch .unmet(.workingSet) where attempts > 0 && returnsMemory(since: ended) {
            try await drained()
            return try await waitingForMemory(attempts: attempts - 1, submit)
        }
    }

    private func returnsMemory(since ended: GPUCommitMetrics.ID) -> Bool { state.withLock { held in !held.isIdle || held.completed != ended } }

    package func clearFault() throws(RenderingError) -> Bool {
        try access.check()
        return try state.withLock { held throws(RenderingError) in
            switch held.fault {
            case nil: return false
            case let fault? where !fault.isRecoverable: throw fault.failure
            case let fault? where !held.frames.isEmpty: throw .ringFaulted(fault.first)
            case .some:
                held.fault = nil
                return true
            }
        }
    }
}
