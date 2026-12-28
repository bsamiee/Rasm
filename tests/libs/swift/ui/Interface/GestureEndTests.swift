internal import AppKit
internal import Pointer
internal import PropertyBased
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct GestureEndTests {
    @Test func aDragHasFinishedOnceEveryButtonIsUp() async {
        let held = Gen.always(ContactPress.held)
        let foreign = Gen.always(ContactPress.foreign)
        let motion = Gen.oneOf(Gen.always(MouseButton.Phase.dragged), Gen.always(MouseButton.Phase.up))
        let steps = zip(Gen.bool, Gen.frequency((2, held), (1, foreign)), Gen.bool, motion)
        await propertyCheck(
            input: steps.array(of: 1...12), Gen.oneOf(held, foreign).array(of: 2...2),
            perform: { steps, releases in
                var state = NSGestureRecognizer.State.possible
                var isPressed = false
                var down: Set<Bool> = []
                func send(_ isOwn: Bool, _ reading: ContactPress, _ isMet: Bool, _ motion: MouseButton.Phase) {
                    let press = isPressed ? reading : .absent
                    let phase: MouseButton.Phase
                    switch down.update(with: isOwn) {
                    case nil where reading == .foreign: return
                    case nil:
                        isPressed = isPressed || isOwn
                        phase = .down
                    case .some where motion == .up:
                        down.remove(isOwn)
                        phase = .up
                    case .some: phase = motion
                    }
                    state = press.next(from: state, on: phase, isOwn: isOwn, isMet: isMet) ?? state
                }
                steps.forEach(send)
                zip([true, false].filter(down.contains), releases).forEach { isOwn, reading in send(isOwn, reading, true, .up) }
                #expect([.ended, .cancelled, .failed].contains(state), "\(state)")
            }, sourceLocation: #Testing::sourceLocation)
    }
}
