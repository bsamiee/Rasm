internal import Concurrency
internal import Foundation
internal import Synchronization
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public final class Watchdog: Sendable {
    private struct Work: Equatable {
        let id: UInt64
        let report: Comment
        let sourceLocation: SourceLocation
    }

    private struct Watch {
        var deadline: QueueDeadline<Work>
        var nextID: UInt64 = 0
        var isPatrolled = false
    }

    private static let start = SuspendingClock.now
    private static let unfinished = Atomic(0)
    private static let refusesEarlyExit: Void = {
        atexit {
            alarm(3)
            switch Watchdog.unfinished.load(ordering: .acquiring) {
            case 0: ()
            default: _exit(EXIT_FAILURE)
            }
        }
    }()

    private let limit: Duration
    private let watch: Mutex<Watch>

    public init(limit: Duration) {
        self.limit = limit
        watch = Mutex(Watch(deadline: QueueDeadline(limit: limit)))
        Self.refusesEarlyExit
    }

    private static var now: Duration { start.duration(to: .now) }

    public func run<Value, Failure: Error>(
        _ work: String = "The body", sourceLocation: SourceLocation = #Testing::sourceLocation, _ body: () async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let work = enter(Test.current.map { test in "\(work) of \(test.name)" } ?? work, sourceLocation)
        Self.unfinished.add(1, ordering: .releasing)
        defer {
            Self.unfinished.subtract(1, ordering: .releasing)
            watch.withLock { watch in watch.deadline.completed(work, at: Self.now) }
        }
        return try await body()
    }

    private func enter(_ name: String, _ sourceLocation: SourceLocation) -> Work {
        let (work, isPatrolled) = watch.withLock { watch in
            let work = Work(id: watch.nextID, report: "\(name) ran past its limit of \(limit), and its process ended", sourceLocation: sourceLocation)
            watch.nextID += 1
            watch.deadline.added(work, at: Self.now)
            return (work, exchange(&watch.isPatrolled, with: true))
        }
        switch isPatrolled {
        case true: ()
        case false: Thread.detachNewThread { [self] in sequence(state: ()) { [self] _ in rest() }.forEach { rest in Thread.sleep(forTimeInterval: rest / .seconds(1)) } }
        }
        return work
    }

    private func rest() -> Duration? {
        let verdict = watch.withLock { watch in
            let verdict = watch.deadline.verdict(at: Self.now)
            watch.isPatrolled = verdict != .idle
            return verdict
        }
        return switch verdict {
        case .idle: nil
        case .waiting(let rest): rest
        case .overdue(let work): expire(work)
        }
    }

    private func expire(_ work: Work) -> Never {
        alarm(1)
        Issue.record(work.report, sourceLocation: work.sourceLocation)
        _exit(EXIT_FAILURE)
    }
}
