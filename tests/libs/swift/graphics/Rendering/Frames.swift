internal import Encoding
internal import Foundation
internal import Synchronization
internal import TestSupport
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
        AnyIterator<@Sendable () -> Void> {
            self.state.withLock { held in
                let next = held.actions.enumerated().lazy.filter { $0.element.at <= end }.min { left, right in (left.element.at, left.offset) < (right.element.at, right.offset) }
                return next.map { index, action in
                    held.actions.remove(at: index)
                    held.now = max(held.now, action.at)
                    return action.run
                }
            }
        }.forEach { action in action() }
        state.withLock { $0.now = max($0.now, end) }
    }
}

final class Frames: Sendable {
    static let timeout = RenderingError.renderTimedOut(GPU.commandLimit)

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

    init(depth: Int = RingDepth.triple.rawValue, sharing other: Frames? = nil) {
        let time = other?.time ?? Time()
        self.time = time
        access = other?.access ?? GPUAccess(scheduler: time.scheduler)
        schedule = FrameSchedule(depth: depth, limit: GPU.commandLimit, access: access)
    }

    var record: Record { held.withLock { $0 } }

    func send(publishing: Bool = false, sourceLocation: SourceLocation = #Testing::sourceLocation) throws -> GPUCommitMetrics.ID {
        try begin(on: #require(try schedule.tryAcquire(), "Every slot is taken", sourceLocation: sourceLocation), publishing: publishing)
    }

    func begin(on slot: Int, publishing: Bool = false) throws(RenderingError) -> GPUCommitMetrics.ID {
        let sent = Mutex<GPUCommitMetrics.ID?>(nil)
        let id = try schedule.begin(
            on: slot, publishing: publishing, answer: { [weak self] id, outcome in self?.held.withLock { $0.answers.append(Answer(id, outcome.failure)) } },
            signal: { [weak self] in self?.held.withLock { $0.signaled.append(sent.withLock { $0 }) } }, retire: { [weak self] in self?.held.withLock { $0.retired.append(sent.withLock { $0 }) } })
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
