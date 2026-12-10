import Concurrency
import CustomDump
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
struct DeferredTests {
    @Test
    func resolvesOnceAndDeliversTheFirstValueToPreAndPostWaiters() async throws {
        let deferred = Deferred<Int>()
        let firstWaiter = Task { try await deferred.wait() }
        let secondWaiter = Task { try await deferred.wait() }
        await Task.yield()

        expectNoDifference(deferred.resolve(7), true)
        expectNoDifference(deferred.resolve(9), false)

        let values = try await [firstWaiter.value, secondWaiter.value, deferred.wait()]
        expectNoDifference(values, [7, 7, 7])
    }

    @Test
    func cancelsASingleWaiterWithoutResolvingTheDeferredValue() async throws {
        let deferred = Deferred<String>()
        let waiter = Task { try await deferred.wait() }
        await Task.yield()
        waiter.cancel()

        await #expect(throws: CancellationError.self) { try await waiter.value }

        expectNoDifference(deferred.resolve("ok"), true)
        let delivered = try await deferred.wait()
        expectNoDifference(delivered, "ok")
    }
}
