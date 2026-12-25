public import CoreGraphics
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct DockSwipe: Equatable, Sendable {
    public enum Motion: Int64, Equatable, Sendable {
        case horizontal = 1
        case vertical = 2
        case pinch = 3
    }

    public enum Phase: Int64, Equatable, Sendable {
        case began = 1
        case changed = 2
        case ended = 4
        case cancelled = 8
    }

    private enum Field: UInt32 {
        case hidType = 110
        case motion = 123
        case phase = 132

        func value(in event: CGEvent) -> Int64? { CGEventField(rawValue: rawValue).map(event.getIntegerValueField) }
    }

    public static let eventType = CGEventType(rawValue: 30)
    private static let hidType: Int64 = 23

    public let senderID: UInt64
    public let motion: Motion
    public let phase: Phase

    public init?(_ event: CGEvent) { self.init(event, senderID: HIDEventReference.isAvailable() ? copyHIDEvent(of: event)?.senderID : nil) }

    init?(_ event: CGEvent, senderID: @autoclosure () -> UInt64?) {
        let isHardwareSwipe = event.type == Self.eventType && Field.hidType.value(in: event) == Self.hidType && event.getIntegerValueField(.eventSourceUnixProcessID) == 0
        switch (isHardwareSwipe ? senderID() : nil, Field.motion.value(in: event).flatMap(Motion.init(rawValue:)), Field.phase.value(in: event).flatMap(Phase.init(rawValue:))) {
        case (let sender?, let motion?, let phase?) where sender != 0: self.init(senderID: sender, motion: motion, phase: phase)
        default: return nil
        }
    }
}
