internal import Concurrency
internal import CustomDump
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
struct DeferredTests {
    @Test
    func resolvesOnceAndDeliversTheFirstValueToPreAndPostWaiters() async throws {
        let deferred = Deferred<Int>()
        let firstWaiter = Task.immediate { try await deferred.wait() }
        let secondWaiter = Task.immediate { try await deferred.wait() }
        expectNoDifference(deferred.resolve(7), true)
        expectNoDifference(deferred.resolve(9), false)

        let values = try await [firstWaiter.value, secondWaiter.value, deferred.wait()]
        expectNoDifference(values, [7, 7, 7])
    }

    @Test
    func cancelsASingleWaiterWithoutResolvingTheDeferredValue() async throws {
        let deferred = Deferred<String>()
        let waiter = Task.immediate { try await deferred.wait() }
        waiter.cancel()

        await #expect(throws: CancellationError.self) { try await waiter.value }

        expectNoDifference(deferred.resolve("ok"), true)
        let delivered = try await deferred.wait()
        expectNoDifference(delivered, "ok")
    }

    @Test
    func cancellationBeforeRegistrationDoesNotConsumeTheResolvedValue() async throws {
        let deferred = Deferred<Int>()
        deferred.resolve(7)
        let start = Deferred<Void>()
        let waiter = Task.immediate {
            try await withTaskCancellationShield { try await start.wait() }
            return try await deferred.wait()
        }
        waiter.cancel()
        start.resolve(())
        await #expect(throws: CancellationError.self) { try await waiter.value }
        let delivered = try await deferred.wait()
        expectNoDifference(delivered, 7)
    }
}
