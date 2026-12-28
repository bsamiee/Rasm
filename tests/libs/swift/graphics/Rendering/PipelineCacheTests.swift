internal import Concurrency
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct PipelineCacheTests {
    @Test func callersAtOnceShareOneCompile() async throws {
        let cache = PipelineCache<String, Int>()
        let compiled = Deferred<Int, RenderingError>()
        let compiles = Mutex(0)
        let executor = ManualExecutor()
        let callers = (0..<8).map { _ in
            Task(executorPreference: executor) {
                try await cache.value(for: "blur") { () async throws(RenderingError) in
                    compiles.withLock { $0 += 1 }
                    return try await compiled.value()
                }
            }
        }
        executor.runUntilIdle()
        compiled.resolve(7)
        executor.release()
        let values = try await callers.concurrentMap { caller in try await caller.value }
        #expect(values == Array(repeating: 7, count: 8))
        #expect(compiles.withLock { $0 } == 1)
    }
}
