// --- [TYPES] ---------------------------------------------------------------------------

public final class InlineExecutor: TaskExecutor {
    public init() {}

    public func enqueue(_ job: consuming ExecutorJob) { unsafe job.runSynchronously(on: asUnownedTaskExecutor()) }
}
