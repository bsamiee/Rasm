internal import Concurrency
internal import Foundation
internal import Synchronization
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public final class Watchdog: Sendable {
    private struct Work: Equatable {
        let id: UInt64
        let name: String
        let entered: Duration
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

    private let watch: Mutex<Watch>

    public init(limit: Duration) {
        watch = Mutex(Watch(deadline: QueueDeadline(limit: limit)))
        Self.refusesEarlyExit
    }

    private static var now: Duration { start.duration(to: .now) }

    public func run<Value, Failure: Error>(
        _ work: String = "The body", sourceLocation: SourceLocation = #Testing::sourceLocation, _ body: () async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        Self.unfinished.add(1, ordering: .releasing)
        let work = enter(Test.current.map { test in "\(work) of \(test.name)" } ?? work, sourceLocation)
        defer {
            _ = rest(completing: work)
            Self.unfinished.subtract(1, ordering: .releasing)
        }
        return try await body()
    }

    private func enter(_ name: String, _ sourceLocation: SourceLocation) -> Work {
        let (work, isPatrolled) = watch.withLock { watch in
            let work = Work(id: watch.nextID, name: name, entered: Self.now, sourceLocation: sourceLocation)
            watch.nextID += 1
            watch.deadline.added(work, at: work.entered)
            return (work, exchange(&watch.isPatrolled, with: true))
        }
        switch isPatrolled {
        case true: ()
        case false: Thread.detachNewThread { [self] in AnyIterator { self.rest() }.forEach { delay in Thread.sleep(forTimeInterval: delay / .seconds(1)) } }
        }
        return work
    }

    private func rest(completing work: Work? = nil) -> Duration? {
        watch.withLock { watch in
            let now = Self.now
            switch watch.deadline.verdict(at: now) {
            case .idle:
                watch.isPatrolled = false
                return nil
            case .waiting(let delay):
                work.map { watch.deadline.completed($0, at: now) }
                return delay
            case .overdue(let oldest): expire(oldest, limit: watch.deadline.limit, elapsed: now - oldest.entered)
            }
        }
    }

    private func expire(_ work: Work, limit: Duration, elapsed: Duration) -> Never {
        alarm(1)
        let location = work.sourceLocation
        let report: Comment = "\(work.name) spent \(limit) at the head of the queue without completing, \(elapsed) since entry"
        try? FileHandle.standardError.write(contentsOf: Data("\(location.fileID):\(location.line):\(location.column): \(report.rawValue)\n".utf8))
        Issue.record(report, sourceLocation: location)
        _exit(EXIT_FAILURE)
    }
}
