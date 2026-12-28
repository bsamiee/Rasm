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

    private enum Field: UInt32 {
        case hidType = 110
        case motion = 123
        case phase = 132

        func value(in event: CGEvent) -> Int64? { CGEventField(rawValue: rawValue).map(event.getIntegerValueField) }
    }

    public static let eventType = CGEventType(rawValue: 30)
    private static let hidType: Int64 = 23
    private static let phases: [CGGesturePhase: GesturePhase] = [.began: .began, .changed: .changed, .ended: .ended, .cancelled: .cancelled]

    public let senderID: UInt64
    public let motion: Motion
    public let phase: GesturePhase

    public init?(_ event: CGEvent) { self.init(event, senderID: HIDEventReference.isAvailable() ? copyHIDEvent(of: event)?.senderID : nil) }

    init?(_ event: CGEvent, senderID: @autoclosure () -> UInt64?) {
        let hardware = event.type == Self.eventType && Field.hidType.value(in: event) == Self.hidType && event.getIntegerValueField(.eventSourceUnixProcessID) == 0
        let motion = hardware ? Field.motion.value(in: event).flatMap(Motion.init(rawValue:)) : nil
        let phase = motion == nil ? nil : Field.phase.value(in: event).flatMap(UInt32.init(exactly:)).flatMap(CGGesturePhase.init(rawValue:)).flatMap { Self.phases[$0] }
        switch (motion, phase, phase == nil ? nil : senderID()) {
        case (let motion?, let phase?, let sender?) where sender != 0: self.init(senderID: sender, motion: motion, phase: phase)
        default: return nil
        }
    }
}
