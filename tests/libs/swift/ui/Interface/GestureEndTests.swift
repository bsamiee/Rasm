internal import AppKit
internal import Pointer
internal import PropertyBased
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct GestureEndTests {
    @Test func aDragHasFinishedOnceEveryButtonIsUp() async {
        await propertyCheck(
            input: Gen.int(in: 0..<24).array(of: 1...12), Gen.int(in: 0..<4),
            perform: { steps, releases in
                var state = NSGestureRecognizer.State.possible
                var isPressed = false
                var down: Set<Bool> = []
                func send(_ isOwn: Bool, isReadable: Bool, hasCrossed: Bool, phase: MouseButton.Phase) {
                    let press: DragPress = !isPressed ? .absent : isReadable ? .held : .foreign
                    let isRunning = [.possible, .began, .changed].contains(state)
                    isPressed = isPressed || (isRunning && isOwn && phase == .down && isReadable)
                    state = isRunning && (phase != .down || isReadable) ? press.next(from: state, on: phase, isOwn: isOwn, hasCrossed: hasCrossed) ?? state : state
                }
                steps.forEach { step in
                    let isOwn = step.isMultiple(of: 2)
                    send(isOwn, isReadable: !(step / 2).isMultiple(of: 3), hasCrossed: (step / 6).isMultiple(of: 2), phase: !down.contains(isOwn) ? .down : step / 12 == 0 ? .dragged : .up)
                    down = !down.contains(isOwn) ? down.union([isOwn]) : step / 12 == 0 ? down : down.subtracting([isOwn])
                }
                down.sorted { own, _ in own }.enumerated().forEach { index, isOwn in send(isOwn, isReadable: releases >> index & 1 == 0, hasCrossed: true, phase: .up) }
                #expect([.ended, .cancelled, .failed].contains(state), "\(state)")
            }, sourceLocation: #Testing::sourceLocation)
    }
}
