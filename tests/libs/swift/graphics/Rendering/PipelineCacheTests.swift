internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func unasked() throws(RenderingError) -> Int {
    Issue.record("A pipeline was compiled again")
    return 0
}

// --- [TESTS] ---------------------------------------------------------------------------

struct PipelineCacheTests {
    @Test func callersAtOnceShareOneCompileThatOneOfThemLeaves() async {
        let cache = PipelineCache<String, Int>()
        let compiled = Deferred<Int, RenderingError>()
        let compiles = Mutex(0)
        let executor = ManualExecutor()
        let callers = (0..<8).map { _ in
            Task(executorPreference: executor) {
                await Result { () async throws(RenderingError) in
                    try await cache.value(for: "blur") { () async throws(RenderingError) in
                        compiles.withLock { $0 += 1 }
                        return try await compiled.value()
                    }
                }
            }
        }
        executor.runUntilIdle()
        callers[0].cancel()
        executor.runUntilIdle()
        compiled.resolve(7)
        executor.release()
        let outcomes = await callers.concurrentMap { caller in await caller.value }
        expectNoDifference(outcomes, [.failure(.cancelled)] + Array(repeating: .success(7), count: 7))
        #expect(compiles.withLock(\.self) == 1)
    }

    @Test func aCompileNobodyWaitsForIsKeptForTheNextCaller() async throws {
        let cache = PipelineCache<String, Int>()
        let compiled = Deferred<Int, RenderingError>()
        #expect(try cache.ready(for: "blur") { () async throws(RenderingError) in try await compiled.value() } == nil)
        compiled.resolve(7)
        let kept = try await cache.value(for: "blur", compile: unasked)
        #expect(kept == 7)
        #expect(try cache.ready(for: "blur", compile: unasked) == 7)
    }

    @Test func anEvictedPipelineStillAnswersTheSubmissionThatRequestedIt() async throws {
        let cache = PipelineCache<String, Int>(limit: 0)
        let waits = SubmissionWaits()
        let first = try waits.collecting { () throws(RenderingError) in try cache.ready(for: "blur") { () async throws(RenderingError) in 7 } }
        #expect(first == nil)
        try await waits.arrive()
        let retry = try waits.collecting { () throws(RenderingError) in try cache.prepared(for: "blur", requiring: .requiredInput, compile: unasked) }
        #expect(retry == 7)
        let next = try await cache.value(for: "blur") { () async throws(RenderingError) in 11 }
        #expect(next == 11)
    }

    @Test func aFailureIsRememberedUntilACallerWaitsForAnotherTry() async throws {
        let cache = PipelineCache<String, Int>()
        await #expect(throws: RenderingError.metal4Unsupported) { try await cache.value(for: "blur") { () async throws(RenderingError) in throw .metal4Unsupported } }
        #expect(throws: RenderingError.metal4Unsupported) { try cache.ready(for: "blur", compile: unasked) }
        let retried = try await cache.value(for: "blur") { () async throws(RenderingError) in 7 }
        #expect(retried == 7)
        #expect(try cache.ready(for: "blur", compile: unasked) == 7)
    }

    @Test func moreCompilesAtOnceThanACacheHoldsStillAnswerTheirCallers() async throws {
        let cache = PipelineCache<Int, Int>(limit: 1)
        let compiled = (0..<2).map { _ in Deferred<Int, RenderingError>() }
        let callers = compiled.indices.map { key in Task.immediate { try await cache.value(for: key) { () async throws(RenderingError) in try await compiled[key].value() } } }
        compiled.indices.reversed().forEach { key in compiled[key].resolve(key + 7) }
        let values = try await callers.concurrentMap { caller in try await caller.value }
        expectNoDifference(values, [7, 8])
    }
}
