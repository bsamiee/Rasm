internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Dispatch
internal import MemberwiseInit
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

@MemberwiseInit final class Snapshot: Sendable {
    let value: Int
    let release: @Sendable () -> Void

    deinit { release() }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct BroadcastTests {
    @Test func deliversToEachSubscriberAndEndsLateSubscribers() async {
        let broadcast = Broadcast<Int>()
        let first = broadcast.stream()
        broadcast.yield(1)
        let second = broadcast.stream(initial: [10])
        let bounded = broadcast.stream(bufferingNewest: 2)
        let deliver = broadcast.enqueue([2, 3])
        broadcast.yield(4)
        broadcast.enqueue([5])?()
        broadcast.finish()
        deliver?()
        broadcast.yield(6)
        #expect(await Array(first) == [1, 2, 3, 4, 5])
        #expect(await Array(second) == [10, 2, 3, 4, 5])
        let received = await Array(bounded)
        expectNoDifference(received.map(\.element), [4, 5])
        expectNoDifference(received.map(\.missed), [2, 0])
        #expect(await Array(broadcast.stream(initial: [20])) == [20])
    }

    @Test(arguments: [(1, [3], [2]), (2, [2, 3], [1, 0])]) func cancellationBeforeResumptionLeavesTheGapForTheNextReader(capacity: Int, elements: [Int], gaps: [Int]) async {
        let broadcast = Broadcast<Int>()
        let events = broadcast.stream(bufferingNewest: capacity)
        let executor = ManualExecutor()
        let waiting = Task(executorPreference: executor) {
            var iterator = events.makeAsyncIterator()
            return await iterator.next(isolation: nil)?.element
        }
        executor.runUntilIdle()
        [1, 2, 3].forEach(broadcast.yield)
        broadcast.finish()
        waiting.cancel()
        executor.release()
        #expect(await waiting.value == nil)
        let remaining = await Array(events)
        expectNoDifference(remaining.map(\.element), elements)
        expectNoDifference(remaining.map(\.missed), gaps)
    }

    // --- [SOURCES]

    @Test func runsItsSourceFromTheFirstSubscriberToTheLast() async {
        let broadcast = Broadcast<Int>()
        let events = Mutex<[String]>([])
        let (stops, stop) = AsyncStream<Void>.makeStream()
        var stopped = stops.makeAsyncIterator()
        let subscribe = {
            broadcast.stream {
                events.withLock { log in log.append("start") }
                return {
                    events.withLock { log in log.append("stop") }
                    stop.yield()
                }
            }
        }
        var streams = [subscribe(), subscribe()]
        streams.removeFirst()
        streams.append(subscribe())
        expectNoDifference(events.withLock(\.self), ["start"])
        streams.removeAll()
        await stopped.next()
        streams = [subscribe()]
        streams.removeAll()
        await stopped.next()
        expectNoDifference(events.withLock(\.self), ["start", "stop", "start", "stop"])
    }

    @Test func subscribersArrivingTogetherShareOneSource() {
        let broadcast = Broadcast<Int>()
        let starts = Atomic(0)
        let streams = Mutex<[AsyncStream<Int>]>([])
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let stream = broadcast.stream {
                starts.add(1, ordering: .relaxed)
                return {}
            }
            streams.withLock { held in held.append(stream) }
        }
        #expect(starts.load(ordering: .relaxed) == 1)
        extendLifetime(streams)
    }

    @Test func aSourceSubscribesToItsOwnBroadcastAsItStartsAndStops() async {
        let broadcast = Broadcast<Int>()
        let nested = Mutex(0)
        let stopped = Deferred<Void, Never>()
        let join = { @Sendable in
            _ = broadcast.stream {
                nested.withLock { starts in starts += 1 }
                return {}
            }
        }
        var stream: AsyncStream<Int>? = broadcast.stream {
            join()
            return {
                join()
                stopped.resolve()
            }
        }
        expectNoDifference(nested.withLock(\.self), 0)
        extendLifetime(stream)
        stream = nil
        _ = await stopped.outcome()
        expectNoDifference(nested.withLock(\.self), 1)
    }

    @Test func aFailedStartIsThrownAndTheNextSubscriberStartsAgain() throws {
        let broadcast = Broadcast<Int>()
        let listener = broadcast.stream()
        #expect(throws: Refusal(field: "start")) { try broadcast.stream { () throws(Refusal) in throw Refusal(field: "start") } }
        let starts = Atomic(0)
        let stream = broadcast.stream {
            starts.add(1, ordering: .relaxed)
            return {}
        }
        #expect(starts.load(ordering: .relaxed) == 1)
        extendLifetime((listener, stream))
    }

    @Test func aFailedStartEndsTheStreamsThatJoinedIt() async {
        let broadcast = Broadcast<Int>()
        let earlier = broadcast.stream()
        let joined = Mutex<[AsyncStream<Int>]>([])
        #expect(throws: Refusal(field: "start")) {
            try broadcast.stream { () throws(Refusal) in
                joined.withLock { streams in streams.append(broadcast.stream()) }
                throw Refusal(field: "start")
            }
        }
        broadcast.yield(1)
        #expect(await Array(joined.withLock { streams in streams[0] }) == [])
        broadcast.finish()
        #expect(await Array(earlier) == [1])
    }

    @Test func aBroadcastFinishedDuringItsStartStopsThatSource() async {
        let broadcast = Broadcast<Int>()
        let stops = Atomic(0)
        let stream = broadcast.stream {
            broadcast.finish()
            return { stops.add(1, ordering: .relaxed) }
        }
        #expect(stops.load(ordering: .relaxed) == 1)
        #expect(!(await stream.contains { _ in true }))
    }

    private static let endings: [@Sendable (inout Broadcast<Int>?) -> Void] = [{ broadcast in broadcast?.finish() }, { broadcast in broadcast = nil }]

    @Test(arguments: endings) func aBroadcastThatFinishesOrGoesStopsItsSourceAndEndsItsStreams(end: @Sendable (inout Broadcast<Int>?) -> Void) async throws {
        let stops = Atomic(0)
        var broadcast: Broadcast<Int>? = Broadcast()
        let stream = try #require(broadcast?.stream(initial: [1], bufferingPolicy: .bufferingOldest(1)) { { stops.add(1, ordering: .relaxed) } })
        broadcast?.yield(2)
        end(&broadcast)
        #expect(stops.load(ordering: .relaxed) == 1)
        #expect(await Array(stream) == [1])
    }

    // --- [RELEASES]

    @Test func elementsUnreadInAReleasedStreamCanReachTheBroadcastAsTheyGo() async {
        let broadcast = Broadcast<Snapshot>()
        let (answers, answer) = AsyncStream<Bool>.makeStream()
        var stream: AsyncStream<Snapshot>? = broadcast.stream()
        broadcast.yield(Snapshot(value: 1) { answer.yield(broadcast.hasSubscribers) })
        extendLifetime(stream)
        stream = nil
        #expect(await answers.first { _ in true } == false)
    }

    @Test func anElementDroppedFromAFullBufferCanPublishWithoutOvertakingItsReplacement() async {
        let broadcast = Broadcast<Snapshot>()
        let seen = Mutex<[Bool]>([])
        let stream = broadcast.stream(bufferingPolicy: .bufferingNewest(1))
        broadcast.yield(
            Snapshot(value: 1) {
                seen.withLock { answers in answers.append(broadcast.hasSubscribers) }
                broadcast.yield(Snapshot(value: 3) {})
            })
        let all = broadcast.stream()
        broadcast.yield(Snapshot(value: 2) {})
        expectNoDifference(seen.withLock(\.self), [true])
        broadcast.finish()
        #expect(await Array(stream.map(\.value)) == [3])
        #expect(await Array(all.map(\.value)) == [2, 3])
    }
}
