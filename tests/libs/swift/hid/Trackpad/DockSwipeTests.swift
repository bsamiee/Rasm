internal import CoreGraphics
internal import CustomDump
internal import Pointer
internal import Testing

@testable internal import Trackpad

// --- [FIXTURES] ------------------------------------------------------------------------

private func dockEvent(type: UInt32 = 30, hidType: Int64 = 23, motion: Int64 = 1, phase: Int64 = 1, sourcePID: Int64 = 0) throws -> CGEvent {
    let event = try #require(CGEvent(source: nil))
    event.type = try #require(CGEventType(rawValue: type))
    try [(110, hidType), (123, motion), (132, phase)].forEach { field, value in event.setIntegerValueField(try #require(CGEventField(rawValue: field)), value: value) }
    event.setIntegerValueField(.eventSourceUnixProcessID, value: sourcePID)
    return event
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DockSwipeTests {
    @Test(arguments: [(Int64(1), Int64(1), DockSwipe.Motion.horizontal, GesturePhase.began), (2, 2, .vertical, .changed), (3, 4, .pinch, .ended), (1, 8, .horizontal, .cancelled)])
    func readsMotionAndPhaseOfAHardwareSwipe(motion: Int64, phase: Int64, expected: DockSwipe.Motion, edge: GesturePhase) throws {
        expectNoDifference(DockSwipe(try dockEvent(motion: motion, phase: phase), senderID: 7), DockSwipe(senderID: 7, motion: expected, phase: edge))
    }

    @Test func refusesWhatIsNoHardwareSwipe() throws {
        let events = try [dockEvent(motion: 4), dockEvent(phase: 3), dockEvent(hidType: 22), dockEvent(type: 29), dockEvent(sourcePID: 501)]
        expectNoDifference(events.map { event in DockSwipe(event, senderID: 7) }, events.map { _ in nil })
        expectNoDifference(try [nil, 0].map { sender in DockSwipe(try dockEvent(), senderID: sender) }, [nil, nil])
        expectNoDifference(DockSwipe(try dockEvent()), nil)
    }
}
