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
        continuation.finish(throwing: Refusal(field: "first"))
        continuation.finish(throwing: Refusal(field: "second"))
        continuation.finish()
        let received = await Array(stream.results())
        expectNoDifference(received, [.success(2), .success(3), .failure(Refusal(field: "first"))])
    }

    @Test func endsWithTheFailureOfItsProducer() async {
        let stream = ThrowingStream<Int, Refusal> { continuation async throws(Refusal) in
            continuation.yield(1)
            throw Refusal(field: "producer")
        }
        let received = await Array(stream.results())
        expectNoDifference(received, [.success(1), .failure(Refusal(field: "producer"))])
    }

    @Test func aFailureIsItsLastResult() async {
        let steps = Atomic(0)
        let stream = ThrowingStream<Int, Refusal> { () async throws(Refusal) in
            switch steps.add(1, ordering: .relaxed).newValue {
            case 1: 1
            default: throw Refusal(field: "source")
            }
        }
        let results = await Array(stream.results().prefix(3))
        expectNoDifference(results, [.success(1), .failure(Refusal(field: "source"))])
    }

    @Test func cancellingTheReaderOfAnUnfoldedStreamReachesItsSource() async {
        let cancelled = Deferred<Void, Never>()
        let stream = ThrowingStream<Int, Refusal>(unfolding: { await Deferred<Int, Never>().outcome()?.get() }, onCancel: { cancelled.resolve() })
        let reader = Task.immediate { await Array(stream.results()) }
        reader.cancel()
        #expect(await reader.value == [])
        #expect(cancelled.isResolved)
    }

    private static let endings: [@Sendable (Refusal) -> (stream: ThrowingStream<Int, Refusal>, finish: @Sendable () -> Void)] = [
        { failure in
            let (stream, continuation) = ThrowingStream<Int, Refusal>.makeStream()
            return (stream, { continuation.finish(throwing: failure) })
        },
        { failure in
            let broadcast = ThrowingStream<Int, Refusal>.Broadcast()
            return (broadcast.stream(), { broadcast.finish(throwing: failure) })
        }
    ]

    @Test(arguments: endings) func aReaderWokenByTheEndFindsItsFailure(end: @Sendable (Refusal) -> (stream: ThrowingStream<Int, Refusal>, finish: @Sendable () -> Void)) async {
        let (stream, finish) = end(Refusal(field: "end"))
        let reader = Task(executorPreference: InlineExecutor()) { await Array(stream.results()) }
        finish()
        #expect(await reader.value == [.failure(Refusal(field: "end"))])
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
