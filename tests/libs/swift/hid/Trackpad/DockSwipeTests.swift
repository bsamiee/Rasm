internal import CoreGraphics
internal import CustomDump
internal import Pointer
internal import Testing

@testable internal import Trackpad

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Packet: Sendable {
    var type: UInt32 = 30
    var hidType: Int64 = 23
    var motion: Int64 = 1
    var phase: Int64 = 1
    var sourcePID: Int64 = 0

    func event() throws -> CGEvent {
        let event = try #require(CGEvent(source: nil))
        event.type = try #require(CGEventType(rawValue: type))
        try [(110, hidType), (123, motion), (132, phase)].forEach { field, value in event.setIntegerValueField(try #require(CGEventField(rawValue: field)), value: value) }
        event.setIntegerValueField(.eventSourceUnixProcessID, value: sourcePID)
        return event
    }
}

private let refused = [
    Packet(type: 29), Packet(hidType: 22), Packet(motion: 4), Packet(phase: -1), Packet(phase: 0), Packet(phase: 3), Packet(phase: 128), Packet(phase: 1 << 32), Packet(sourcePID: 501)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct DockSwipeTests {
    @Test(arguments: [(1, 1, .horizontal, .began), (2, 2, .vertical, .changed), (3, 4, .pinch, .ended), (1, 8, .horizontal, .cancelled)] as [(Int64, Int64, DockSwipe.Motion, GesturePhase)])
    func readsMotionAndPhaseOfAHardwareSwipe(motion: Int64, phase: Int64, expected: DockSwipe.Motion, edge: GesturePhase) throws {
        expectNoDifference(DockSwipe(try Packet(motion: motion, phase: phase).event(), senderID: 7), DockSwipe(senderID: 7, motion: expected, phase: edge))
    }

    @Test func readsHowFarAndHowFastASwipeWent() throws {
        let event = try Packet(motion: 2, phase: 2).event()
        try [(124, 0.25), (129, 1.5), (130, -2)].forEach { field, value in event.setDoubleValueField(try #require(CGEventField(rawValue: field)), value: value) }
        let swipe = try #require(DockSwipe(event, senderID: 7))
        expectNoDifference([swipe.progress, swipe.velocity.x, swipe.velocity.y], [0.25, 1.5, -2])
    }

    @Test(arguments: [nil, 0] as [UInt64?]) func refusesASwipeWithoutItsSender(sender: UInt64?) throws { expectNoDifference(DockSwipe(try Packet().event(), senderID: sender), nil) }

    @Test(arguments: refused) private func refusesWhatIsNoHardwareSwipeWithoutLookingUpItsSender(packet: Packet) throws {
        func sender() -> UInt64? {
            Issue.record("The sender of a refused event was looked up")
            return 7
        }
        expectNoDifference(DockSwipe(try packet.event(), senderID: sender()), nil)
    }
}
