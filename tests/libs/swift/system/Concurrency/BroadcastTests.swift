internal import Concurrency
internal import Dispatch
internal import Synchronization
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func elements(of stream: AsyncStream<Int>) async -> [Int] { await stream.reduce(into: []) { elements, element in elements.append(element) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct BroadcastTests {
    @Test func deliversToEachSubscriberAndEndsLateSubscribers() async {
        let broadcast = Broadcast<Int>()
        let first = broadcast.stream()
        broadcast.yield(1)
        let second = broadcast.stream(initial: [10])
        broadcast.yield(2)
        broadcast.finish()
        broadcast.yield(3)
        #expect(await elements(of: first) == [1, 2])
        #expect(await elements(of: second) == [10, 2])
        #expect(await elements(of: broadcast.stream(initial: [20])) == [20])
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
        #expect(events.withLock(\.self) == ["start"])
        streams.removeAll()
        await stopped.next()
        streams = [subscribe()]
        streams.removeAll()
        await stopped.next()
        #expect(events.withLock(\.self) == ["start", "stop", "start", "stop"])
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
        withExtendedLifetime(streams) {}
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
        #expect(nested.withLock(\.self) == 0)
        withExtendedLifetime(stream) {}
        stream = nil
        _ = await stopped.outcome()
        #expect(nested.withLock(\.self) == 1)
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
        withExtendedLifetime((listener, stream)) {}
    }

    @Test func aBroadcastFinishedDuringItsStartStopsThatSource() async {
        let broadcast = Broadcast<Int>()
        let stops = Atomic(0)
        let stream = broadcast.stream {
            broadcast.finish()
            return { stops.add(1, ordering: .relaxed) }
        }
        #expect(stops.load(ordering: .relaxed) == 1)
        #expect(await stream.first { _ in true } == nil)
    }
}
