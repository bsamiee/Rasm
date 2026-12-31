internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ManualExecutor: TaskExecutor {
    private let held = Mutex<ArraySlice<UnownedJob>?>([])

    public init() {}

    package var pending: Int? { held.withLock { $0?.count } }

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        held.withLock { jobs in jobs?.append(job) } ?? globalConcurrentExecutor.enqueue(job)
    }

    public func runUntilIdle(limit: Int = .max) {
        AnyIterator { self.held.withLock { jobs in jobs?.popFirst() } }.prefix(limit).forEach { job in unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }

    public func release() { held.withLock { $0.take() }?.forEach { job in globalConcurrentExecutor.enqueue(job) } }
}
