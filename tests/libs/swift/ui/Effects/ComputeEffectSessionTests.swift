internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ComputeEffectSessionTests {
    @Test func scopesOfTwoTypesDifferThoughTheirNumbersAreEqual() {
        let root = ComputeEffectSession.Identity.root
        #expect(Set([root.appending(1), root.appending(1), root.appending(UInt8(1))]).count == 2)
    }
}
