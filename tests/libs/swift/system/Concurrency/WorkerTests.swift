internal import Concurrency
internal import CustomDump
internal import TestSupport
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
        let started = Recorded<Int>()
        let first = Deferred<Void, Never>()
        let worker = Worker<Int> { element in
            started.append(element)
            first.resolve()
            _ = await Deferred<Void, Never>().outcome()
        }
        (1...3).forEach { element in worker.yield(element) }
        _ = await first.outcome()
        worker.cancel()
        await worker.finish()
        expectNoDifference(started.elements, [1])
    }

    @Test(arguments: [false, true]) func aBoundedWorkerReportsDisplacementAndItsLastAcceptedJob(cancel: Bool) async {
        let entered = Deferred<Void, Never>()
        let release = Deferred<Void, Never>()
        let visits = Recorded<Int>()
        let worker = Worker<Int>(bufferingPolicy: .bufferingNewest(1)) { element in
            visits.append(element)
            entered.resolve()
            _ = await release.outcome()
        }
        worker.yield(1)
        _ = await entered.outcome()
        worker.yield(2)
        switch worker.yield(3) {
        case .dropped(let element): #expect(element == 2)
        default: Issue.record("The third job must displace the second")
        }
        (cancel ? worker : nil)?.cancel()
        (cancel ? nil : release)?.resolve()
        await worker.finish()
        expectNoDifference(visits.elements, cancel ? [1] : [1, 3])
        switch worker.yield(4) {
        case .terminated: break
        default: Issue.record("A finished worker cannot accept another job")
        }
    }
}
