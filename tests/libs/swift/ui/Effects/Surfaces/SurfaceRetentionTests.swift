internal import CustomDump
internal import Host
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceRetentionTests {
    private static func turn(_ retention: SurfaceRetention, shown: Bool, permitted: Bool = true, for rest: Duration? = .seconds(10)) -> SurfaceRetention {
        retention.next(isShown: shown, permitsShaders: permitted, hiddenRetention: rest)
    }

    @Test func aHiddenSurfaceReturnsItsMemoryHoweverOftenItsValueChanges() {
        let hidden: [SurfaceRetention] = [.leaving(.seconds(10)), .rested, .empty]
        expectNoDifference(Self.turn(.held, shown: false), .leaving(.seconds(10)))
        expectNoDifference(hidden.map { left in Self.turn(left, shown: false) }, hidden)
        expectNoDifference(hidden.map { left in Self.turn(left, shown: true) }, [.held, .held, .held])
    }

    @Test(arguments: [(true, nil, .held), (false, .seconds(10), .empty), (false, nil, .empty)] as [(Bool, Duration?, SurfaceRetention)]) func onlyABudgetWithoutShadersTakesWhatACallerKeeps(
        permitted: Bool, rest: Duration?, next: SurfaceRetention
    ) { expectNoDifference(Self.turn(.held, shown: false, permitted: permitted, for: rest), next) }

    // --- [WAIT]

    @MainActor @Test(.timeLimit(.minutes(1))) func pressureDuringARestEmptiesTheSurfaceAtOnce() async {
        let (pressure, report) = AsyncStream<MemoryPressure>.makeStream()
        [MemoryPressure.normal, .critical, .normal].forEach { level in report.yield(level) }
        var settled: [SurfaceRetention] = []
        await SurfaceRetention.wait(for: .seconds(10), clock: HeldClock.stopped, pressure: pressure) { next in settled.append(next) }
        expectNoDifference(settled, [.empty])
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func pressureAfterARestStillEmptiesTheSurface() async {
        let (pressure, report) = AsyncStream<MemoryPressure>.makeStream()
        var settled: [SurfaceRetention] = []
        await SurfaceRetention.wait(for: .seconds(10), clock: HeldClock(), pressure: pressure) { next in
            settled.append(next)
            [MemoryPressure.critical, .normal].forEach { level in report.yield(level) }
        }
        expectNoDifference(settled, [.rested, .empty])
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func aRestRunsItsTimeOnceNoPressureCanCome() async {
        let (pressure, report) = AsyncStream<MemoryPressure>.makeStream()
        report.finish()
        var settled: [SurfaceRetention] = []
        await SurfaceRetention.wait(for: .seconds(10), clock: HeldClock(), pressure: pressure) { next in settled.append(next) }
        expectNoDifference(settled, [.rested])
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func aWaitThatEndsAfterTheSurfaceCameBackTakesNothing() async {
        let (pressure, report) = AsyncStream<MemoryPressure>.makeStream()
        var settled: [SurfaceRetention] = []
        let waiting = Task { @MainActor in await SurfaceRetention.wait(for: .seconds(10), clock: HeldClock(), pressure: pressure) { next in settled.append(next) } }
        waiting.cancel()
        report.yield(.critical)
        await waiting.value
        expectNoDifference(settled, [])
    }
}
