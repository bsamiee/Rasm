internal import Concurrency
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
        #expect(received.elements == [2, 3])
        #expect(received.failure == Refusal(field: "first"))
    }

    @Test func endsWithTheFailureOfItsProducer() async {
        let received = await read(
            ThrowingStream { continuation async throws(Refusal) in
                continuation.yield(1)
                throw Refusal(field: "producer")
            })
        #expect(received.elements == [1])
        #expect(received.failure == Refusal(field: "producer"))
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
