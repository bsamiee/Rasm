public import Clocks
public import Foundation
internal import Synchronization

// --- [CONSTANTS] -----------------------------------------------------------------------

extension Date {
    public static let testEpoch = Date(timeIntervalSince1970: 1_735_689_600)
}

extension Locale {
    public static let testPOSIX = Locale(identifier: "en_US_POSIX")
}

extension TimeZone {
    public static let testGMT = TimeZone.gmt
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class DeterministicClock: Sendable {
    // --- [STATE]

    private let current: Mutex<Date>

    public init(now: Date = .testEpoch) {
        current = Mutex(now)
    }

    // --- [TIME]

    public var now: Date {
        current.withLock { date in date }
    }

    public func advance(by interval: TimeInterval) {
        current.withLock { date in
            date = date.addingTimeInterval(interval)
        }
    }

    public func set(_ date: Date) {
        current.withLock { currentDate in
            currentDate = date
        }
    }

    public func callAsFunction() -> Date {
        now
    }
}

public final class ManualTaskExecutor: TaskExecutor, SerialExecutor, Sendable {
    // --- [STATE]

    private let jobs = Mutex<[UnownedJob]>([])

    public init() {}

    // --- [EXECUTION]

    public var pendingCount: Int {
        jobs.withLock { queue in queue.count }
    }

    public func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        jobs.withLock { queue in
            queue.append(unowned)
        }
    }

    public func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        unsafe UnownedSerialExecutor(ordinary: self)
    }

    public func asUnownedTaskExecutor() -> UnownedTaskExecutor {
        unsafe UnownedTaskExecutor(ordinary: self)
    }

    public func runNext() -> Bool {
        let next: UnownedJob? = jobs.withLock { queue in
            queue.isEmpty ? nil : queue.removeFirst()
        }
        guard let next else { return false }
        unsafe next.runSynchronously(isolatedTo: asUnownedSerialExecutor(), taskExecutor: asUnownedTaskExecutor())
        return true
    }

    public func drain() {
        while runNext() {}
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum NeverCompleting: Sendable {
    public static func wait() async throws(CancellationError) {
        let (stream, continuation) = AsyncStream<Never>.makeStream()
        await withTaskCancellationHandler {
            for await _ in stream {}
        } onCancel: {
            continuation.finish()
        }
        if Task.isCancelled {
            throw CancellationError()
        }
    }
}

public func makeTestClock() -> TestClock<Duration> {
    TestClock()
}
