internal import AsyncAlgorithms
internal import CustomDump
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Concurrency

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Change: Equatable, Sendable {
    let key: Int?
    let value: Int
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct CoalescingTests {
    @Test func aRepeatedKeyMovesBehindPendingChangesWithoutReplacingDiscreteEvents() async {
        let first = Change(key: nil, value: 0)
        let latest = (1...100).map { key in Change(key: key, value: key) }
        let second = Change(key: nil, value: 101)
        let replacements = (102...1_000).map { value in Change(key: 1, value: value) }
        let pending = Mutex(ArraySlice([first] + latest + [second] + replacements))
        let exhausted = Deferred<Void, Never>()
        let changes = AsyncStream<Change> {
            switch pending.withLock({ $0.popFirst() }) {
            case let change?: return change
            case nil:
                exhausted.resolve()
                return nil
            }
        }
        let received = await Array(
            changes.coalesced(by: \.key, limit: 2).map { change in
                _ = await exhausted.outcome()
                return change
            })
        expectNoDifference(received, [first] + Array(latest.dropFirst()) + [second, Change(key: 1, value: 1_000)])
    }

    @Test(arguments: [(0, 1), (1, 1), (8, 8)]) func aBusyReaderReceivesEveryDiscreteEventInOrder(limit: Int, pending: Int) async {
        let events = Array(0..<100)
        let read = Atomic(0)
        let full = Deferred<Void, Never>()
        let source = events.async.map { @Sendable value in
            read.add(1, ordering: .relaxed)
            switch value {
            case pending: full.resolve()
            default: ()
            }
            return value
        }
        let changes = source.coalesced(by: { _ in Int?.none }, limit: limit)
        let unused = changes.makeAsyncIterator()
        #expect(read.load(ordering: .relaxed) == 0)
        let held = Deferred<Int, Never>()
        let received = await Array(
            changes.map { value in
                _ = await full.outcome()
                held.resolve(read.load(ordering: .relaxed))
                return value
            })
        extendLifetime(unused)
        #expect(await held.outcome() == .success(pending + 1))
        expectNoDifference(received, events)
    }

    @Test func abandoningAnIteratorStopsItsProductionWhileTheSequenceStaysAlive() async {
        let waiting = Deferred<Void, Never>()
        let ended = Deferred<Void, Never>()
        let projected = Recorded<Int>()
        let source = [1, 2].async.map { @Sendable value in
            switch value {
            case 1: return Snapshot(value: value) {}
            default:
                waiting.resolve()
                _ = await Result(catching: Task.waitForCancellation)
                return Snapshot(value: value) { ended.resolve() }
            }
        }
        let changes = source.coalesced(
            by: { snapshot in
                projected.append(snapshot.value)
                return snapshot.value
            }, limit: 1)
        let unused = changes.makeAsyncIterator()
        var active = Optional(changes.makeAsyncIterator())
        #expect(await active?.next(isolation: nil)?.value == 1)
        _ = await waiting.outcome()
        active = nil
        #expect(await ended.outcome() != nil)
        expectNoDifference(projected.elements, [1])
        extendLifetime((changes, unused))
    }

    @Test func onlyRemovingADiscreteRecordPermitsAnotherPull() async throws {
        let (arrivals, arrival) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let backlog = Backlog<String, Int>(limit: 1)
        let keyed = backlog.append(1, for: "motion")
        #expect(keyed == nil)
        let space = try #require(backlog.append(2, for: nil))
        arrival.yield()
        arrival.finish()
        var iterator = arrivals.makeAsyncIterator()
        let first = await backlog.next(after: &iterator)
        #expect(first?.element == 1)
        #expect(!space.isResolved)
        let second = await backlog.next(after: &iterator)
        #expect(second?.element == 2)
        #expect(space.isResolved)
        let ending = await backlog.next(after: &iterator)
        #expect(ending == nil)
    }

    @Test func aFailureFollowsAllPendingEventsAndEndsTheIterator() async throws {
        let (source, continuation) = ThrowingStream<Int, Refusal>.makeStream()
        [1, 2].forEach { value in continuation.yield(value) }
        continuation.finish(throwing: Refusal("source"))
        var iterator = source.coalesced(by: { _ in Int?.none }, limit: 1).makeAsyncIterator()
        #expect(try await iterator.next(isolation: nil) == 1)
        #expect(try await iterator.next(isolation: nil) == 2)
        await #expect(throws: Refusal("source")) { try await iterator.next(isolation: nil) }
        #expect(try await iterator.next(isolation: nil) == nil)
    }
}
