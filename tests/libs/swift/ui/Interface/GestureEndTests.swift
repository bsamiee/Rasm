internal import AppKit
internal import CustomDump
internal import Pointer
internal import PropertyBased
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct GestureEndTests {
    @Test func aPressHasFinishedOnceItsButtonIsUp() async {
        await propertyCheck(
            input: Gen.bool.array(of: 2...12),
            perform: { met in
                let phases = [MouseButton.Phase.down] + Array(repeating: .dragged, count: met.count - 2) + [.up]
                let state = zip(phases, met).reduce(NSGestureRecognizer.State.possible) { state, step in state.following(step.0, isMet: step.1) ?? state }
                expectNoDifference(state, met.contains(true) ? .ended : .failed)
            }, sourceLocation: #Testing::sourceLocation)
    }
}
