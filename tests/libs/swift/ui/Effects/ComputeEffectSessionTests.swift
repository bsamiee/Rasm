internal import Rendering
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ComputeEffectSessionTests {
    @Test func scopesOfTwoTypesDifferThoughTheirNumbersAreEqual() {
        let root = ComputeEffectSession.Identity.root
        #expect(Set([root.appending(1), root.appending(1), root.appending(UInt8(1))]).count == 2)
    }

    @Test func aPreparationStoppedBeforeItsEndSaysSo() async {
        let failures = await withTaskGroup(of: [RenderingError].self) { group in
            group.cancelAll()
            group.addTask { await EffectLibrary.prewarm(passes: [.disabled]) }
            return await group.next()
        }
        #expect(failures == [.cancelled])
    }
}
