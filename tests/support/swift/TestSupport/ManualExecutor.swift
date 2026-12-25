internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ManualExecutor: TaskExecutor {
    private let held = Mutex<ArraySlice<UnownedJob>?>([])

    public init() {}

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        held.withLock { jobs in jobs?.append(job) } ?? globalConcurrentExecutor.enqueue(job)
    }

    public func runUntilIdle() { AnyIterator { self.held.withLock { jobs in jobs?.popFirst() } }.forEach { job in unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) } }

    public func release() { (held.withLock { jobs in jobs.take() } ?? []).forEach { job in globalConcurrentExecutor.enqueue(job) } }
}
