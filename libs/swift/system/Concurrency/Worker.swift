// --- [TYPES] ---------------------------------------------------------------------------

public final class Worker<Element: Sendable>: Sendable {
    private let queue: AsyncStream<Element>.Continuation
    private let task: Task<Void, Never>

    public init(
        name: String? = nil, priority: TaskPriority? = nil, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, isolation: isolated (any Actor)? = #isolation,
        _ work: @escaping (Element) async -> Void
    ) {
        let (elements, queue) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        self.queue = queue
        task = Task(name: name, priority: priority) {
            _ = isolation
            await elements.prefix { _ in !Task.isCancelled }.forEach { element in await work(element) }
        }
    }

    deinit { cancel() }

    @discardableResult public func yield(_ element: Element) -> AsyncStream<Element>.Continuation.YieldResult { queue.yield(element) }

    public func finish() async {
        queue.finish()
        await task.value
    }

    public func cancel() {
        queue.finish()
        task.cancel()
    }
}
