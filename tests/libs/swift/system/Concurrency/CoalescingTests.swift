internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Change: Equatable, Sendable {
    let key: Int?
    let value: Int
}

private struct Lost: Error {}

private func read(_ changes: [Change], limit: Int = .max) async -> [Change] {
    let taken = Deferred<Void, Never>()
    let coalesced = (changes.map(Optional.some) + [nil]).async.coalesced(
        by: { change in
            switch change {
            case let change?: return change.key
            case nil:
                taken.resolve()
                return nil
            }
        }, limit: limit)
    return await Array(
        coalesced.compactMap { change in
            _ = await taken.outcome()
            return change
        })
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct CoalescingTests {
    @Test func keepsTheLatestOfEachKeyWhileItsReaderIsBusy() async {
        let received = await read((0..<1_000).map { value in Change(key: 1, value: value) } + [Change(key: 2, value: 0)])
        #expect(received.count <= 3)
        expectNoDifference(received.suffix(2), [Change(key: 1, value: 999), Change(key: 2, value: 0)])
    }

    @Test func movesARepeatedKeyBehindWhatCameSince() async {
        let received = await read([Change(key: 0, value: 0), Change(key: 1, value: 1), Change(key: 2, value: 2), Change(key: 1, value: 3)])
        expectNoDifference(received.suffix(2), [Change(key: 2, value: 2), Change(key: 1, value: 3)])
    }

    @Test func holdsNoMoreThanItsLimitOfElementsWithoutAKey() async {
        let received = await read((0..<100).map { value in Change(key: nil, value: value) }, limit: 8)
        #expect(received.count <= 9)
        #expect(received.first == Change(key: nil, value: 0))
    }

    @Test func readsAgainPastItsLimitOnceWhatWaitedIsTaken() async {
        let (source, continuation) = AsyncStream<Int>.makeStream()
        var iterator = source.coalesced(by: { _ in Int?.none }, limit: 1).makeAsyncIterator()
        await (0..<3).async.forEach { value in
            continuation.yield(value)
            #expect(await iterator.next(isolation: nil) == value)
        }
    }

    @Test func releasingItEndsItsSource() async {
        let ended = Deferred<Void, Never>()
        let (source, continuation) = AsyncStream<Int>.makeStream()
        continuation.onTermination = { _ in ended.resolve() }
        var coalesced = Optional(source.coalesced(by: \.self, limit: 1))
        continuation.yield(1)
        #expect(await coalesced?.first { _ in true } == 1)
        coalesced = nil
        #expect(await ended.outcome() != nil)
    }

    @Test func keepsAnElementWithoutAKeyThoughManyKeysWait() async {
        let received = await read((0..<100).map { value in Change(key: value, value: value) } + [Change(key: nil, value: 100)], limit: 8)
        #expect(received.last == Change(key: nil, value: 100))
        #expect(received.count == 101)
    }
    @Test func endsWithTheFailureOfItsSourceAfterEverythingThatWaited() async throws {
        let (source, continuation) = AsyncThrowingStream<Change, any Error>.makeStream()
        continuation.yield(Change(key: 1, value: 0))
        continuation.finish(throwing: Lost())
        let received = await Array(source.coalesced(by: \.key, limit: 8).results())
        #expect(received.count == 2)
        #expect(try received.first?.get() == Change(key: 1, value: 0))
        #expect(throws: Lost.self) { try received.last?.get() }
    }
}
