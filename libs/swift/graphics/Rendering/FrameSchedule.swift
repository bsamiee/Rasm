internal import Concurrency
internal import DequeModule
internal import Foundation
internal import Synchronization
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

final class FrameSchedule: Sendable {
    struct Feedback: Sendable {
        let start: TimeInterval
        let end: TimeInterval
        let error: NSError?
    }

    struct Fault: Sendable {
        let first: GPUCommitMetrics.ID
        let failure: RenderingError
        let settled: Deferred<Void, RenderingError>

        var reason: GPUFault { failure.gpuFault ?? .internal }

        var isRecoverable: Bool {
            switch reason {
            case .displaced, .outOfMemory, .timedOut, .invalidAccess: true
            case .internal, .refused: false
            }
        }

        func joined(by other: Self) -> Self { Self(first: min(first, other.first), failure: other.reason > reason ? other.failure : failure, settled: settled) }
    }

    private struct Frame: Sendable {
        let id: GPUCommitMetrics.ID
        let slot: Int
        let retire: @Sendable (GPUCommitMetrics.ID, Result<Feedback, RenderingError>) -> Void
        var feedback: Feedback?

        func outcome(after fault: Fault?) -> Result<Feedback, RenderingError>? {
            feedback.map { feedback in
                let failure = feedback.error.map { RenderingError.submissionFailed(id, $0) } ?? fault.flatMap { id > $0.first ? .ringFaulted($0.first) : nil }
                return failure.map(Result.failure) ?? .success(feedback)
            }
        }
    }

    private struct State {
        var free: Deque<Int>
        var waiting: Deque<Deferred<Int, RenderingError>> = []
        var frames: Deque<Frame> = []
        var last: GPUCommitMetrics.ID = 0
        var completed: GPUCommitMetrics.ID = 0
        var fault: Fault?

        func check() throws(RenderingError) {
            switch fault {
            case let fault?: throw .ringFaulted(fault.first)
            case nil: ()
            }
        }

        mutating func take(or waiter: Deferred<Int, RenderingError>? = nil) -> Int? {
            let slot = free.popFirst()
            waiting.append(contentsOf: slot == nil ? [waiter].compactMap(\.self) : [])
            return slot
        }

        mutating func retired() -> [(frame: Frame, outcome: Result<Feedback, RenderingError>)] {
            let finished = frames.prefix { $0.feedback != nil }
            completed = finished.last?.id ?? completed
            defer { frames.removeFirst(finished.count) }
            return finished.compactMap { frame in frame.outcome(after: fault).map { (frame, $0) } }
        }
    }

    private let access: GPUAccess
    private let state: Mutex<State>

    init(depth: Int, access: GPUAccess) {
        self.access = access
        state = Mutex(State(free: Deque(0..<depth)))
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

    func acquire() async throws(RenderingError) -> Int {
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
            _ = await withTaskCancellationShield { await waiter.outcome() }?.map(release)
            throw .cancelled
        }
    }

    func release(_ slot: Int) {
        let waiter = state.withLock { held in
            let waiter = held.waiting.popFirst()
            held.free.append(contentsOf: waiter == nil ? [slot] : [])
            return waiter
        }
        switch waiter?.resolve(slot) {
        case false?: release(slot)
        case true?, nil: ()
        }
    }

    // --- [FRAMES]

    func begin(on slot: Int, retire: @escaping @Sendable (GPUCommitMetrics.ID, Result<Feedback, RenderingError>) -> Void) throws(RenderingError) -> GPUCommitMetrics.ID {
        try access.check()
        return try state.withLock { held throws(RenderingError) in
            try held.check()
            held.last += 1
            held.frames.append(Frame(id: held.last, slot: slot, retire: retire))
            return held.last
        }
    }

    func complete(_ id: GPUCommitMetrics.ID, with feedback: Feedback) {
        let failure = feedback.error.map { RenderingError.submissionFailed(id, $0) }
        let (known, refused, retired) = state.withLock { held in
            let known = held.fault?.reason
            let fault = failure.map { Fault(first: id, failure: $0, settled: Deferred()) }
            held.fault = held.fault.map { earlier in fault.map(earlier.joined(by:)) ?? earlier } ?? fault
            held.frames.indices.filter { held.frames[$0].id == id }.forEach { held.frames[$0].feedback = feedback }
            return (known, fault == nil ? [] : exchange(&held.waiting, with: []), held.retired())
        }
        access.record(failure, following: known)
        refused.forEach { $0.resolve(with: .failure(.ringFaulted(id))) }
        retired.forEach { frame, outcome in
            frame.retire(frame.id, outcome)
            release(frame.slot)
        }
        state.withLock { held in held.frames.isEmpty || held.fault?.isRecoverable == false ? held.fault?.settled : nil }?.resolve()
    }

    // --- [RECOVERY]

    func settled() async throws(RenderingError) { try await fault?.settled.value() }

    func clearFault() throws(RenderingError) -> Bool {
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
