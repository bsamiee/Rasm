// --- [TYPES] ---------------------------------------------------------------------------

final class InlineExecutor: TaskExecutor {
    func enqueue(_ job: consuming ExecutorJob) { unsafe job.runSynchronously(on: asUnownedTaskExecutor()) }
}
