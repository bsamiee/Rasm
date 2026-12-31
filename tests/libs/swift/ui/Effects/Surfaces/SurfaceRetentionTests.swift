internal import CustomDump
internal import Host
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceRetentionTests {
    @Test(
        arguments: [
            (.held, .seconds(10), .leaving(.seconds(10))), (.leaving(.seconds(10)), .seconds(10), .leaving(.seconds(10))), (.leaving(.seconds(10)), .seconds(3), .leaving(.seconds(3))),
            (.rested, .seconds(10), .rested), (.empty, .seconds(10), .empty), (.held, nil, .held), (.leaving(.seconds(10)), nil, .held), (.rested, nil, .rested), (.empty, nil, .empty)
        ] as [(SurfaceRetention, Duration?, SurfaceRetention)]) func onlyAnActiveTimerFollowsAChangedRetentionPeriod(current: SurfaceRetention, duration: Duration?, hidden: SurfaceRetention)
    {
        #expect(current.next(isShown: false, permitsShaders: true, hiddenRetention: duration) == hidden)
        #expect(current.next(isShown: true, permitsShaders: true, hiddenRetention: duration) == .held)
        #expect(current.next(isShown: false, permitsShaders: false, hiddenRetention: duration) == .empty)
        #expect(current.next(isShown: true, permitsShaders: false, hiddenRetention: duration) == .empty)
    }

    enum Event: String, CaseIterable, Codable { case pressureBeforeRest, pressureAtRest, pressureAfterRest, finished, returned }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: Event.allCases) func hiddenMemoryFollowsTheSamePressureStreamThroughRest(event: Event) async throws {
        let (pressure, report) = AsyncStream<MemoryPressure>.makeStream()
        let (pauses, pause) = Call<Duration, Void>.held()
        var waits = pauses.makeAsyncIterator()
        let (changes, change) = AsyncStream<SurfaceRetention>.makeStream()
        let spike: [MemoryPressure] = [event == .pressureBeforeRest ? .warning : .critical, .normal]
        func send(_ readings: [MemoryPressure]) { readings.forEach { reading in report.yield(reading) } }
        let waiting = Task { @MainActor in
            var settled: [SurfaceRetention] = []
            await SurfaceRetention.wait(for: .seconds(10), clock: HeldClock(pause: pause), pressure: pressure) { next in
                settled.append(next)
                change.yield(next)
                send(event == .pressureAtRest && next == .rested ? spike : [])
            }
            change.finish()
            return settled
        }
        defer {
            report.finish()
            waiting.cancel()
        }
        let deadline = try #require(await waits.next())
        #expect(deadline.input == .seconds(10))
        let act: @MainActor () async -> [SurfaceRetention] =
            switch event {
            case .pressureBeforeRest:
                {
                    send(spike)
                    return [.empty]
                }
            case .pressureAtRest:
                {
                    deadline.answer()
                    return [.rested, .empty]
                }
            case .pressureAfterRest:
                {
                    deadline.answer()
                    var updates = changes.makeAsyncIterator()
                    let rested = await updates.next(isolation: #isolation)
                    #expect(rested == .rested)
                    send(spike)
                    return [.rested, .empty]
                }
            case .finished:
                {
                    report.finish()
                    deadline.answer()
                    return [.rested]
                }
            case .returned:
                {
                    waiting.cancel()
                    deadline.answer()
                    send(spike)
                    return []
                }
            }
        send([.normal])
        let expected = await act()
        let settled = await waiting.value
        expectNoDifference(settled, expected)
    }
}
