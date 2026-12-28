internal import CustomDump
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct SurfaceRetentionTests {
    private static func turn(_ retention: inout SurfaceRetention, shown: Bool, permitted: Bool = true, for rest: Duration? = .seconds(10)) -> [SurfaceRetention.Step] {
        retention.update(isShown: shown, permitsShaders: permitted, hiddenRetention: rest)
    }

    @Test func aHiddenSurfaceReturnsItsMemoryHoweverOftenItsValueChanges() {
        var retention = SurfaceRetention()
        let hiddenAtFirst = Self.turn(&retention, shown: false)
        let shown = Self.turn(&retention, shown: true)
        let hidden = (0..<3).map { _ in Self.turn(&retention, shown: false) }
        let rested = retention.endWait(1, isMemoryShort: false)
        let updated = Self.turn(&retention, shown: false)
        let short = retention.endWait(1, isMemoryShort: true)
        let updatedAgain = Self.turn(&retention, shown: false)
        expectNoDifference(
            [hiddenAtFirst, shown] + hidden + [rested, updated, short, updatedAgain], [[], [.cancelWait, .mount], [.wait(.seconds(10), id: 1)], [], [], [.releaseDrawables], [], [.release], []])
        expectNoDifference(Self.turn(&retention, shown: true), [.cancelWait, .mount])
    }

    @Test func aWaitThatEndsAfterTheSurfaceCameBackTakesNothing() {
        var retention = SurfaceRetention()
        let turns = [true, false, true].map { shown in Self.turn(&retention, shown: shown) }
        let late = retention.endWait(1, isMemoryShort: true)
        let hidden = Self.turn(&retention, shown: false)
        let older = retention.endWait(1, isMemoryShort: false)
        let short = retention.endWait(2, isMemoryShort: true)
        retention.clear()
        let back = [true, false].map { shown in Self.turn(&retention, shown: shown) }
        let oldest = retention.endWait(1, isMemoryShort: true)
        expectNoDifference(back + [oldest], [[.cancelWait, .mount], [.wait(.seconds(10), id: 3)], []])
        expectNoDifference(turns + [late, hidden, older, short], [[.cancelWait, .mount], [.wait(.seconds(10), id: 1)], [.cancelWait], [], [.wait(.seconds(10), id: 2)], [], [.release]])
    }

    @Test(arguments: [(true, nil, []), (false, .seconds(10), [.cancelWait, .release]), (false, nil, [.cancelWait, .release])] as [(Bool, Duration?, [SurfaceRetention.Step])])
    func onlyABudgetWithoutShadersTakesWhatACallerKeeps(permitted: Bool, rest: Duration?, steps: [SurfaceRetention.Step]) {
        var retention = SurfaceRetention()
        _ = Self.turn(&retention, shown: true, for: rest)
        expectNoDifference(Self.turn(&retention, shown: false, permitted: permitted, for: rest), steps)
    }
}
