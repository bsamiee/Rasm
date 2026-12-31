public import CoreGraphics
internal import MacOSSPI
internal import MemberwiseInit
public import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct DockSwipe: Equatable, Sendable {
    public enum Motion: Int64, Equatable, Sendable {
        case horizontal = 1
        case vertical = 2
        case pinch = 3
    }

    public static let eventType = CGEventType(rawValue: kCGSEventDockControl)

    public let senderID: UInt64
    public let motion: Motion
    public let phase: GesturePhase

    public init?(_ event: CGEvent) { self.init(event, senderID: HIDEventReference.isAvailable() ? copyHIDEvent(of: event)?.senderID : nil) }

    init?(_ event: CGEvent, senderID: @autoclosure () -> UInt64?) {
        func value(of field: UInt32) -> Int64? { CGEventField(rawValue: field).map(event.getIntegerValueField) }
        let isHardware = event.type == Self.eventType && value(of: kCGEventGestureHIDType) == kIOHIDEventTypeDockSwipe && event.getIntegerValueField(.eventSourceUnixProcessID) == 0
        let motion = isHardware ? value(of: kCGEventGestureSwipeMotion).flatMap(Motion.init(rawValue:)) : nil
        let phase = motion.flatMap { _ in value(of: kCGEventGesturePhase) }.flatMap(UInt32.init(exactly:)).flatMap(CGGesturePhase.init(rawValue:)).flatMap(GesturePhase.init(gesture:))
        switch (motion, phase, phase.flatMap { _ in senderID() }) {
        case (let motion?, let phase?, let sender?) where sender != 0: self.init(senderID: sender, motion: motion, phase: phase)
        default: return nil
        }
    }
}
