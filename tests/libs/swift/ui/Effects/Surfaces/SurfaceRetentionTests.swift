internal import CustomDump
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceRetentionTests {
    private static func turn(_ retention: SurfaceRetention, shown: Bool, permitted: Bool = true, for rest: Duration? = .seconds(10)) -> SurfaceRetention {
        retention.next(isShown: shown, permitsShaders: permitted, hiddenRetention: rest)
    }

    @Test func aHiddenSurfaceReturnsItsMemoryHoweverOftenItsValueChanges() {
        let hiddenAtFirst = Self.turn(.empty, shown: false)
        let shown = Self.turn(hiddenAtFirst, shown: true)
        let hidden = Self.turn(shown, shown: false)
        let hiddenStill = Self.turn(hidden, shown: false)
        let rested = hiddenStill.settled(isMemoryShort: false)
        let updated = Self.turn(rested, shown: false)
        let short = updated.settled(isMemoryShort: true)
        let updatedAgain = Self.turn(short, shown: false)
        expectNoDifference(
            [hiddenAtFirst, shown, hidden, hiddenStill, rested, updated, short, updatedAgain],
            [.empty, .held, .leaving(.seconds(10)), .leaving(.seconds(10)), .rested, .rested, .empty, .empty])
        expectNoDifference([rested, updatedAgain].map { left in Self.turn(left, shown: true) }, [.held, .held])
    }

    @Test(arguments: [true, false]) func aWaitThatEndsAfterTheSurfaceCameBackTakesNothing(isMemoryShort: Bool) {
        let back = Self.turn(.leaving(.seconds(10)), shown: true)
        expectNoDifference([back, SurfaceRetention.empty].map { left in left.settled(isMemoryShort: isMemoryShort) }, [.held, .empty])
    }

    @Test(arguments: [(true, nil, .held), (false, .seconds(10), .empty), (false, nil, .empty)] as [(Bool, Duration?, SurfaceRetention)])
    func onlyABudgetWithoutShadersTakesWhatACallerKeeps(permitted: Bool, rest: Duration?, next: SurfaceRetention) {
        expectNoDifference(Self.turn(.held, shown: false, permitted: permitted, for: rest), next)
    }
}
