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
    let first = await iterator.next(isolation: nil)
    _ = await taken.outcome()
    continuation.finish()
    var rest: [Change] = []
    while let change = await iterator.next(isolation: nil) { rest.append(change) }
    return ([first].compactMap(\.self) + rest).filter { change in change.key != -1 }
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
        var received: [Int] = []
        var iterator = source.coalesced(by: { _ in Int?.none }, limit: 1).makeAsyncIterator()
        await (0..<3).async.forEach { value in
            continuation.yield(value)
            received += [await iterator.next(isolation: nil)].compactMap(\.self)
        }
        expectNoDifference(received, [0, 1, 2])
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
