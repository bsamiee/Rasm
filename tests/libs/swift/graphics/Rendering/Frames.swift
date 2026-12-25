internal import Foundation
internal import Synchronization
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

extension NSError {
    static func gpu(_ driver: Int) -> NSError {
        let reason = NSError(domain: "IOGPUCommandQueueErrorDomain", code: driver)
        let command = NSError(domain: "MTL4CommandQueueErrorDomain", code: 1, userInfo: [NSUnderlyingErrorKey: reason])
        return NSError(domain: "MTL4CommandQueueErrorDomain", code: 1, userInfo: [NSUnderlyingErrorKey: command])
    }
}

final class Time: Sendable {
    private let state = Mutex<(now: Duration, actions: [(at: Duration, run: @Sendable () -> Void)])>((.zero, []))

    var scheduler: Scheduler { Scheduler(elapsed: { self.state.withLock(\.now) }, after: { delay, action in self.state.withLock { held in held.actions.append((held.now + delay, action)) } }) }

    var pendingCount: Int { state.withLock { $0.actions.count } }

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
    let time: Time
    let schedule: FrameSchedule
    private let outcomes = Mutex<[GPUCommitMetrics.ID: [RenderingError?]]>([:])
    private let signals = Mutex(0)
    private let retirements = Mutex(0)

    init(depth: Int = 3, limit: Duration = .seconds(3), sharing other: Frames? = nil) {
        let time = other?.time ?? Time()
        self.time = time
        access = other?.access ?? GPUAccess(scheduler: time.scheduler)
        schedule = FrameSchedule(depth: depth, limit: limit, access: access)
    }

    private let access: GPUAccess

    var results: [GPUCommitMetrics.ID: [RenderingError?]] { outcomes.withLock { $0 } }
    var signalCount: Int { signals.withLock { $0 } }
    var retiredCount: Int { retirements.withLock { $0 } }

    func send() throws -> GPUCommitMetrics.ID {
        let slot = try #require(try schedule.tryAcquire(), "Every slot is taken")
        return try schedule.begin(
            on: slot, answer: { [self] id, outcome in record(outcome, of: id) }, signal: { [self] in signals.withLock { $0 += 1 } }, retire: { [self] in retirements.withLock { $0 += 1 } })
    }

    private func record(_ outcome: Result<FrameSchedule.Feedback, RenderingError>, of id: GPUCommitMetrics.ID) {
        outcomes.withLock { held in
            switch outcome {
            case .success: held[id, default: []].append(nil)
            case .failure(let error): held[id, default: []].append(error)
            }
        }
    }

    func finish(_ id: GPUCommitMetrics.ID, _ driver: Int? = nil) { schedule.complete(id, with: .init(start: 1, end: 2, error: driver.map(NSError.gpu))) }

    func recover() async throws {
        try await schedule.settled()
        _ = try schedule.clearFault()
    }
}
