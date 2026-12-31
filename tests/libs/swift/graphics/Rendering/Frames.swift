internal import Foundation
internal import Synchronization
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

final class Time: Sendable {
    private let state = Mutex<(now: Duration, actions: [(at: Duration, run: @Sendable () -> Void)])>((.zero, []))

    var scheduler: Scheduler { Scheduler(elapsed: { self.state.withLock(\.now) }, after: { delay, action in self.state.withLock { held in held.actions.append((held.now + delay, action)) } }) }
    var pendingCount: Int { state.withLock { $0.actions.count } }

    func elapse(_ duration: Duration) { state.withLock { $0.now += duration } }

    func advance(by duration: Duration) {
        let end = state.withLock { $0.now + duration }
        AnyIterator {
            self.state.withLock { held in
                held.actions.indices.filter { held.actions[$0].at <= end }.min { first, second in held.actions[first].at < held.actions[second].at }.map { index in
                    let action = held.actions.remove(at: index)
                    held.now = max(held.now, action.at)
                    return action.run
                }
            }
        }.forEach { action in action() }
        state.withLock { $0.now = end }
    }
}

final class Frames: Sendable {
    struct Answer: Equatable {
        let id: GPUCommitMetrics.ID
        let error: RenderingError?

        init(_ id: GPUCommitMetrics.ID, _ error: RenderingError? = nil) { (self.id, self.error) = (id, error) }
    }

    struct Record: Equatable {
        var answers: [Answer] = []
        var signaled: [GPUCommitMetrics.ID?] = []
        var retired: [GPUCommitMetrics.ID?] = []
    }

    let time: Time
    let schedule: FrameSchedule
    private let access: GPUAccess
    private let held = Mutex(Record())

    init(depth: Int = 3, sharing other: Frames? = nil) {
        let time = other?.time ?? Time()
        self.time = time
        access = other?.access ?? GPUAccess(scheduler: time.scheduler)
        schedule = FrameSchedule(depth: depth, limit: .seconds(3), access: access)
    }

    var record: Record { held.withLock { $0 } }

    func send(publishing: Bool = false) throws -> GPUCommitMetrics.ID { try begin(on: #require(try schedule.tryAcquire(), "Every slot is taken"), publishing: publishing) }

    func begin(on slot: Int, publishing: Bool = false) throws(RenderingError) -> GPUCommitMetrics.ID {
        let sent = Mutex<GPUCommitMetrics.ID?>(nil)
        let id = try schedule.begin(
            on: slot, publishing: publishing,
            answer: { [self] id, outcome in
                let failure: RenderingError? =
                    switch outcome {
                    case .success: nil
                    case .failure(let error): error
                    }
                held.withLock { $0.answers.append(Answer(id, failure)) }
            },
            signal: { [self] in
                let id = sent.withLock { $0 }
                held.withLock { $0.signaled.append(id) }
            },
            retire: { [self] in
                let id = sent.withLock { $0 }
                held.withLock { $0.retired.append(id) }
            })
        sent.withLock { $0 = id }
        return id
    }

    func finish(_ id: GPUCommitMetrics.ID, _ driver: Int? = nil) { schedule.complete(id, with: .init(start: 1, end: 2, error: driver.map(NSError.gpu))) }

    func recover() async throws(RenderingError) {
        try await schedule.settled()
        _ = try schedule.clearFault()
    }
}

extension NSError {
    static func driver(_ code: Int) -> NSError { NSError(domain: "IOGPUCommandQueueErrorDomain", code: code) }

    static func metal(_ code: Int, _ causes: NSError...) -> NSError {
        NSError(domain: "MTL4CommandQueueErrorDomain", code: code, userInfo: causes.count == 1 ? [NSUnderlyingErrorKey: causes[0]] : [NSMultipleUnderlyingErrorsKey: causes])
    }

    static func gpu(_ code: Int) -> NSError { .metal(1, .metal(1, .driver(code))) }
}
