internal import CustomDump
internal import Interface
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageTransitionStateTests {
    private static func updated(_ state: ImageTransitionState<Int, String>, to key: Int, _ source: String, at time: Double, by policy: Motion.Policy = .system) -> ImageTransitionState<Int, String> {
        var state = state
        state.update(key: key, source: source, transition: PictureTransition<FlatGeometry>.crossfade, at: time, duration: 1, curve: .linear, motionPolicy: policy)
        return state
    }

    private static let crossing = updated(ImageTransitionState(key: 0, source: "first"), to: 1, "second", at: 0)

    @Test func aCrossingSentBackTakesTheTimeItHasRun() throws {
        var state = Self.updated(Self.crossing, to: 0, "again", at: 0.25)
        let back = try #require(state.active)
        #expect(abs(back.startProgress - 0.75) < 1e-6)
        #expect(abs(back.duration - 0.25) < 1e-6)
        let settles = [state.settle(at: 0.45), state.settle(at: 0.55)]
        expectNoDifference(settles, [false, true])
        expectNoDifference(state.presentedSource, "again")
    }

    @Test(arguments: [(0.4, 0), (0.6, 1)]) func aThirdPageLeavesFromTheOneThatShowsMore(time: Double, from: Int) {
        expectNoDifference(Self.updated(Self.crossing, to: 2, "third", at: time).active?.fromKey, from)
    }

    @Test func aPersonWithoutMotionSeesTheNewPageAtOnce() {
        let state = Self.updated(Self.crossing, to: 2, "third", at: 0.1, by: .disabled)
        #expect(!state.isTransitioning)
        expectNoDifference(state.presentedSource, "third")
    }
}
