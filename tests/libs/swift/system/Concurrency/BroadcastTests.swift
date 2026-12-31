internal import AsyncAlgorithms
internal import CustomDump
internal import Dispatch
internal import MemberwiseInit
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Concurrency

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
        let lock = Mutex(())
        let deliver = lock.withLock { _ in broadcast.enqueue([2, 3]) }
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

    @Test func aSlowSubscriberAccountsForLossBeforeItsFirstPull() async {
        let broadcast = Broadcast<Int>()
        let slow = broadcast.stream(bufferingNewest: 1)
        var fast = broadcast.stream(bufferingNewest: 1).makeAsyncIterator()
        let fastValues = await (1...3).async.reduce(into: [Int?]()) { received, value in
            broadcast.yield(value)
            let next = await fast.next(isolation: nil)
            #expect(next?.missed == 0)
            received.append(next?.element)
        }
        #expect(fastValues == [1, 2, 3])
        broadcast.finish()
        let received = await Array(slow)
        expectNoDifference(received.map(\.element), [3])
        expectNoDifference(received.map(\.missed), [2])
    }

    @Test(arguments: [
        (1, ["A1", "A2"], ["A2"], [0]),
        (1, ["Press", "A1", "Release", "B1"], ["Press", "Release", "B1"], [0, 1, 0]),
        (1, ["A1", "B1", "Release", "B2"], ["Release", "B2"], [1, 0]),
        (1, ["A1", "B1", "C1"], ["C1"], [2]),
        (2, ["A1", "Release", "B1", "A2"], ["Release", "B1", "A2"], [0, 0, 0])
    ])
    func reportsEvictionAtTheFirstSurvivingEvent(capacity: Int, input: [String], expected: [String], gaps: [Int]) async {
        let broadcast = Broadcast<String>()
        let events = broadcast.stream(bufferingNewest: capacity, coalescingBy: { $0.count == 2 ? $0.first : nil })
        input.forEach(broadcast.yield)
        broadcast.finish()
        let received = await Array(events)
        expectNoDifference(received.map(\.element), expected)
        expectNoDifference(received.map(\.missed), gaps)
    }

    @Test func compactingReplacementsRetainsDiscreteNilsAndEveryRelease() async {
        let broadcast = Broadcast<Int?>()
        let events = broadcast.stream(bufferingNewest: 1, coalescingBy: { value in value.flatMap { $0 > 0 ? 1 : nil } })
        broadcast.yield(nil)
        (1...1_000).forEach { broadcast.yield($0) }
        [-1, -2, -3].forEach { broadcast.yield($0) }
        broadcast.finish()
        let received = await Array(events)
        expectNoDifference(received.map(\.element), [nil, 1_000, -1, -2, -3])
        expectNoDifference(received.map(\.missed), [0, 0, 0, 0, 0])
    }

    @Test func abandoningABacklogAndCancellingAnotherReleasesBothSubscriptions() async {
        let broadcast = Broadcast<Snapshot>()
        let stopped = Deferred<Void, Never>()
        let stops = Atomic(0)
        var source: AsyncStream<Snapshot>? = broadcast.stream {
            {
                stops.add(1, ordering: .relaxed)
                stopped.resolve()
            }
        }
        let released = Deferred<Void, Never>()
        let stream = broadcast.stream(bufferingNewest: 1, coalescingBy: { $0.value })
        let executor = ManualExecutor()
        defer { executor.release() }
        let reader = Task(executorPreference: executor) {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next(isolation: nil)?.element.value
        }
        executor.runUntilIdle()
        reader.cancel()
        executor.runUntilIdle()
        #expect(await reader.value == nil)
        do {
            let unread = broadcast.stream(bufferingNewest: 1, coalescingBy: { $0.value })
            broadcast.yield(Snapshot(value: 1) { released.resolve() })
            extendLifetime(unread)
        }
        extendLifetime(source)
        source = nil
        _ = await stopped.outcome()
        #expect(await released.outcome() != nil)
        #expect(stops.load(ordering: .relaxed) == 1)
        #expect(!broadcast.hasSubscribers)
    }

    @Test(arguments: [(1, [3], [2]), (2, [2, 3], [1, 0])]) func cancellationBeforeResumptionLeavesTheGapForTheNextReader(capacity: Int, elements: [Int], gaps: [Int]) async {
        let broadcast = Broadcast<Int>()
        let events = broadcast.stream(bufferingNewest: capacity)
        let executor = ManualExecutor()
        defer { executor.release() }
        let waiting = Task(executorPreference: executor) {
            var iterator = events.makeAsyncIterator()
            return await iterator.next(isolation: nil)?.element
        }
        executor.runUntilIdle()
        [1, 2, 3].forEach(broadcast.yield)
        broadcast.finish()
        waiting.cancel()
        executor.runUntilIdle()
        #expect(await waiting.value == nil)
        let remaining = await Array(events)
        expectNoDifference(remaining.map(\.element), elements)
        expectNoDifference(remaining.map(\.missed), gaps)
    }

    // --- [SOURCES]

    @Test func runsItsSourceFromTheFirstSubscriberToTheLast() async {
        let broadcast = Broadcast<Int>()
        let events = Recorded<String>()
        let (stops, stop) = AsyncStream<Void>.makeStream()
        var stopped = stops.makeAsyncIterator()
        let subscribe = {
            broadcast.stream {
                events.append("start")
                return {
                    events.append("stop")
                    stop.yield()
                }
            }
        }
        var streams = [subscribe(), subscribe()]
        streams.removeFirst()
        streams.append(subscribe())
        expectNoDifference(events.elements, ["start"])
        streams.removeAll()
        await stopped.next()
        streams = [subscribe()]
        streams.removeAll()
        await stopped.next()
        expectNoDifference(events.elements, ["start", "stop", "start", "stop"])
    }

    @Test func subscribersArrivingTogetherShareOneSource() {
        let broadcast = Broadcast<Int>()
        let starts = Atomic(0)
        let streams = Recorded<AsyncStream<Int>>()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let stream = broadcast.stream {
                starts.add(1, ordering: .relaxed)
                return {}
            }
            streams.append(stream)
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

    @Test func aFailedStartEndsTheStreamsThatJoinedIt() async {
        let broadcast = Broadcast<Int>()
        let earlier = broadcast.stream()
        let joined = Recorded<AsyncStream<Int>>()
        let entered = Deferred<Void, Never>()
        let release = Deferred<Void, Never>()
        let refusal = Deferred<Refusal, Never>()
        DispatchQueue.global().async {
            do throws(Refusal) {
                _ = try broadcast.stream { () throws(Refusal) in
                    joined.append(broadcast.stream())
                    entered.resolve()
                    _ = release.wait()
                    throw Refusal("start")
                }
                refusal.resolve(Refusal("unexpected success"))
            } catch {
                refusal.resolve(error)
            }
        }
        _ = await entered.outcome()
        let independent = broadcast.stream()
        release.resolve()
        #expect(await refusal.outcome() == .success(Refusal("start")))
        let starts = Atomic(0)
        let retry = broadcast.stream {
            starts.add(1, ordering: .relaxed)
            return {}
        }
        broadcast.yield(1)
        broadcast.finish()
        #expect(await Array(joined.elements[0]) == [])
        #expect(await Array(earlier) == [1])
        #expect(await Array(independent) == [1])
        #expect(await Array(retry) == [1])
        #expect(starts.load(ordering: .relaxed) == 1)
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

    @Test(arguments: [true, false]) func aBroadcastThatFinishesOrGoesStopsItsSourceAndEndsItsStreams(end: Bool) async throws {
        let stops = Atomic(0)
        var broadcast: Broadcast<Int>? = Broadcast()
        let stream = try #require(broadcast?.stream(initial: [1], bufferingPolicy: .bufferingOldest(1)) { { stops.add(1, ordering: .relaxed) } })
        broadcast?.yield(2)
        let retained = end ? broadcast : nil
        broadcast = nil
        retained?.finish()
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
        let seen = Recorded<Bool>()
        let stream = broadcast.stream(bufferingPolicy: .bufferingNewest(1))
        broadcast.yield(
            Snapshot(value: 1) {
                seen.append(broadcast.hasSubscribers)
                broadcast.yield(Snapshot(value: 3) {})
            })
        let all = broadcast.stream()
        broadcast.yield(Snapshot(value: 2) {})
        expectNoDifference(seen.elements, [true])
        broadcast.finish()
        #expect(await Array(stream.map(\.value)) == [3])
        #expect(await Array(all.map(\.value)) == [2, 3])
    }
}
