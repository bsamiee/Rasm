internal import Concurrency
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Change: Equatable, Sendable {
    let key: Int?
    let value: Int
}

private func read(_ changes: [Change], limit: Int = .max) async -> [Change] {
    let (source, continuation) = AsyncStream<Change>.makeStream()
    let taken = Deferred<Void, Never>()
    let coalesced = source.coalesced(
        by: { change in
            (change.key == -1 ? taken : nil)?.resolve()
            return change.key
        }, limit: limit)
    changes.forEach { change in continuation.yield(change) }
    continuation.yield(Change(key: -1, value: 0))
    var iterator = coalesced.makeAsyncIterator()
    let first = await iterator.next()
    _ = await taken.outcome()
    continuation.finish()
    var rest: [Change] = []
    while let change = await iterator.next() { rest.append(change) }
    return ([first].compactMap(\.self) + rest).filter { change in change.key != -1 }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct CoalescingTests {
    @Test func keepsTheLatestOfEachKeyWhileItsReaderIsBusy() async {
        let received = await read((0..<1_000).map { value in Change(key: 1, value: value) } + [Change(key: 2, value: 0)])
        #expect(received.count <= 3)
        #expect(received.suffix(2) == [Change(key: 1, value: 999), Change(key: 2, value: 0)])
    }

    @Test func movesARepeatedKeyBehindWhatCameSince() async {
        let received = await read([Change(key: 0, value: 0), Change(key: 1, value: 1), Change(key: 2, value: 2), Change(key: 1, value: 3)])
        #expect(received.suffix(2) == [Change(key: 2, value: 2), Change(key: 1, value: 3)])
    }

    @Test func holdsNoMoreThanItsLimitOfElementsWithoutAKey() async {
        let received = await read((0..<100).map { value in Change(key: nil, value: value) }, limit: 8)
        #expect(received.count <= 9)
        #expect(received.first == Change(key: nil, value: 0))
    }
}
