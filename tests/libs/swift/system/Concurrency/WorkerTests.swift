internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor private final class Receiver { var elements: [Int] = [] }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct WorkerTests {
    @Test @MainActor func finishesTheElementsItHoldsOnTheActorThatMadeIt() async {
        let receiver = Receiver()
        let worker = Worker<Int> { element in
            MainActor.assertIsolated()
            await Task.yield()
            receiver.elements.append(element)
        }
        (1...3).forEach { element in worker.yield(element) }
        await worker.finish()
        worker.yield(4)
        expectNoDifference(receiver.elements, [1, 2, 3])
    }

    @Test func releasingItCancelsTheWorkInHand() async {
        let (started, cancelled) = (Deferred<Void, Never>(), Deferred<Int, Never>())
        var worker: Worker<Int>? = Worker { element in
            started.resolve()
            _ = await Deferred<Void, Never>().outcome()
            cancelled.resolve(element)
        }
        worker?.yield(1)
        worker?.yield(2)
        _ = await started.outcome()
        worker = nil
        #expect(await cancelled.outcome() == .success(1))
    }

    @Test func startsNoElementOnceItIsCancelled() async {
        let started = Mutex<[Int]>([])
        let first = Deferred<Void, Never>()
        let worker = Worker<Int> { element in
            started.withLock { elements in elements.append(element) }
            first.resolve()
            _ = await Deferred<Void, Never>().outcome()
        }
        (1...3).forEach { element in worker.yield(element) }
        _ = await first.outcome()
        worker.cancel()
        await worker.finish()
        expectNoDifference(started.withLock(\.self), [1])
    }
}
