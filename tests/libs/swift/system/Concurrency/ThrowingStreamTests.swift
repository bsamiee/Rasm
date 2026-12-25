internal import Concurrency
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func read(_ stream: ThrowingStream<Int, Refusal>) async -> (elements: [Int], failure: Refusal?) {
    var elements: [Int] = []
    do throws(Refusal) { try await stream.forEach { element throws(Refusal) in elements.append(element) } } catch { return (elements, error) }
    return (elements, nil)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ThrowingStreamTests {
    @Test func deliversWhatItHoldsAheadOfTheFirstEnding() async {
        let (stream, continuation) = ThrowingStream<Int, Refusal>.makeStream(bufferingPolicy: .bufferingNewest(2))
        [1, 2, 3].forEach { element in continuation.yield(element) }
        continuation.finish(throwing: Refusal(field: "first"))
        continuation.finish(throwing: Refusal(field: "second"))
        continuation.finish()
        let received = await read(stream)
        expectNoDifference(received.elements, [2, 3])
        #expect(received.failure == Refusal(field: "first"))
    }

    @Test func endsWithTheFailureOfItsProducer() async {
        let received = await read(
            ThrowingStream { continuation async throws(Refusal) in
                continuation.yield(1)
                throw Refusal(field: "producer")
            })
        expectNoDifference(received.elements, [1])
        #expect(received.failure == Refusal(field: "producer"))
    }

    @Test func aFailureIsItsLastResult() async {
        let steps = Atomic(0)
        let stream = ThrowingStream<Int, Refusal> { () async throws(Refusal) in
            switch steps.add(1, ordering: .relaxed).newValue {
            case 1: 1
            default: throw Refusal(field: "source")
            }
        }
        let results = await stream.results().prefix(3).reduce(into: []) { results, result in results.append(result) }
        expectNoDifference(results, [.success(1), .failure(Refusal(field: "source"))])
    }

    @Test func cancellingTheReaderOfAnUnfoldedStreamReachesItsSource() async {
        let cancelled = Deferred<Void, Never>()
        let stream = ThrowingStream<Int, Refusal>(unfolding: { await Deferred<Int, Never>().outcome()?.get() }, onCancel: { cancelled.resolve() })
        let reader = Task.immediate { await read(stream) }
        reader.cancel()
        #expect(await reader.value.elements == [])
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
        let reader = Task(executorPreference: InlineExecutor()) { await read(stream) }
        finish()
        #expect(await reader.value.failure == Refusal(field: "end"))
    }

    @Test func releasingTheStreamCancelsItsProducer() async {
        let cancelled = Deferred<Void, Never>()
        let produce: @Sendable (ThrowingStream<Int, Never>.Continuation) async -> Void = { continuation in
            continuation.yield(1)
            _ = await Deferred<Void, Never>().outcome()
            cancelled.resolve()
        }
        #expect(await ThrowingStream(produce).first { _ in true } == 1)
        #expect(await cancelled.outcome() != nil)
    }
}
