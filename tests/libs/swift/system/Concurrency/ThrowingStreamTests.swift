internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ThrowingStreamTests {
    @Test func deliversWhatItHoldsAheadOfTheFirstEnding() async {
        let (stream, continuation) = ThrowingStream<Int, Refusal>.makeStream(bufferingPolicy: .bufferingNewest(2))
        [1, 2, 3].forEach { element in continuation.yield(element) }
        continuation.finish(throwing: Refusal("first"))
        continuation.finish(throwing: Refusal("second"))
        continuation.finish()
        let received = await Array(stream.results())
        expectNoDifference(received, [.success(2), .success(3), .failure(Refusal("first"))])
    }

    @Test func endsWithTheFailureOfItsProducer() async {
        let stream = ThrowingStream<Int, Refusal> { continuation async throws(Refusal) in
            continuation.yield(1)
            throw Refusal("producer")
        }
        let received = await Array(stream.results())
        expectNoDifference(received, [.success(1), .failure(Refusal("producer"))])
    }

    @Test func aFailureIsItsLastResult() async {
        let steps = Atomic(0)
        let stream = ThrowingStream<Int, Refusal> { () async throws(Refusal) in
            switch steps.add(1, ordering: .relaxed).newValue {
            case 1: 1
            default: throw Refusal("source")
            }
        }
        let results = await Array(stream.results().prefix(3))
        expectNoDifference(results, [.success(1), .failure(Refusal("source"))])
    }

    @Test(arguments: [Refusal.cancelled, Refusal("source")]) func eachCancelledIteratorThrowsItsSourceFailureOnce(failure: Refusal) async throws {
        let pulls = Recorded<Bool>()
        let stream = ThrowingStream<Int, Refusal>(pulling: {
            pulls.append(Task.isCancelled)
            return .failure(failure)
        })
        try await Task { () async throws in
            var first = stream.makeAsyncIterator()
            var second = stream.makeAsyncIterator()
            Task.cancelCurrent()
            await #expect(throws: failure) { try await first.next(isolation: #isolation) }
            let firstEnd = try await first.next(isolation: #isolation)
            #expect(firstEnd == nil)
            await #expect(throws: failure) { try await second.next(isolation: #isolation) }
            let secondEnd = try await second.next(isolation: #isolation)
            #expect(secondEnd == nil)
        }.value
        expectNoDifference(pulls.elements, [true, true])
    }

    @Test(arguments: [false, true]) func aBroadcastReaderKeepsTheFirstOfCancellationAndFailure(cancelFirst: Bool) async {
        let source = ThrowingStream<Int, Refusal>.Broadcast()
        let stream = source.stream()
        let executor = ManualExecutor()
        let reader = Task(executorPreference: executor) {
            var iterator = stream.makeAsyncIterator()
            return await Result { () async throws(Refusal) in try await iterator.next() }
        }
        executor.runUntilIdle()
        let failure = Refusal("source")
        let actions: [() -> Void] = [reader.cancel, { source.finish(throwing: failure) }]
        (cancelFirst ? actions : Array(actions.reversed())).forEach { action in action() }
        executor.release()
        #expect(await reader.value == (cancelFirst ? .success(nil) : .failure(failure)))
        #expect(await Array(source.stream().results()) == [.failure(failure)])
    }

    @Test func cancellingTheReaderOfAnUnfoldedStreamReachesItsSource() async {
        let cancelled = Deferred<Void, Never>()
        let stream = ThrowingStream<Int, Refusal>(unfolding: { await Deferred<Int, Never>().outcome()?.get() }, onCancel: { cancelled.resolve() })
        let reader = Task.immediate { await Array(stream.results()) }
        reader.cancel()
        #expect(await reader.value == [])
        #expect(cancelled.isResolved)
    }

    @Test(arguments: [true, false]) func aReaderWokenByTheEndFindsItsFailure(end: Bool) async {
        let failure = Refusal("end")
        let (stream, continuation) = ThrowingStream<Int, Refusal>.makeStream()
        let broadcast = ThrowingStream<Int, Refusal>.Broadcast()
        let subscription = end ? broadcast.stream() : stream
        let reader = Task(executorPreference: InlineExecutor()) { await Array(subscription.results()) }
        let finish = end ? broadcast.finish(throwing:) : continuation.finish(throwing:)
        finish(failure)
        #expect(await reader.value == [.failure(failure)])
    }

    @Test func droppingAnUnreadStreamCancelsTheProducerAndRunsLateCleanup() async {
        let entered = Deferred<Void, Never>()
        let cancelled = Deferred<Bool, Never>()
        let cleanup = Deferred<Bool, Never>()
        var stream: ThrowingStream<Int, Never>? = ThrowingStream { continuation in
            entered.resolve()
            _ = await Result(catching: Task.waitForCancellation)
            cancelled.resolve(Task.isCancelled)
            continuation.onTermination = { reason in
                switch reason {
                case .cancelled: cleanup.resolve(true)
                default: cleanup.resolve(false)
                }
            }
        }
        _ = await entered.outcome()
        extendLifetime(stream)
        stream = nil
        #expect(await cancelled.outcome() == .success(true))
        #expect(await cleanup.outcome() == .success(true))
    }

    @Test func replacingCleanupCanReenterAndARegistrationAfterFinishRunsImmediately() async {
        let (stream, continuation) = ThrowingStream<Int, Refusal>.makeStream()
        let calls = Recorded<String>()
        continuation.onTermination = {
            [
                release = Snapshot(value: 1) {
                    continuation.yield(1)
                    calls.append("released")
                }
            ] _ in extendLifetime(release)
        }
        continuation.onTermination = { _ in calls.append("finished") }
        continuation.finish()
        continuation.onTermination = { _ in calls.append("late") }
        let values = await Array(stream.results())
        expectNoDifference(values, [.success(1)])
        expectNoDifference(calls.elements, ["released", "finished", "late"])
    }

    @Test func releasingTheStreamCancelsItsProducerAndRunsItsCleanup() async {
        let cancelled = Deferred<Void, Never>()
        let released = Deferred<Void, Never>()
        let produce: @Sendable (ThrowingStream<Int, Never>.Continuation) async -> Void = { continuation in
            continuation.onTermination = { _ in released.resolve() }
            continuation.yield(1)
            _ = await Result(catching: Task.waitForCancellation)
            cancelled.resolve()
        }
        #expect(await ThrowingStream(produce).first { _ in true } == 1)
        #expect(await cancelled.outcome() != nil)
        #expect(await released.outcome() != nil)
    }
}
