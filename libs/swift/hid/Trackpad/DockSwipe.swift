public import CoreGraphics
internal import MacOSSPI

// --- [MODELS] --------------------------------------------------------------------------

public struct DockSwipe: Equatable, Sendable {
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

    private static let hidType = CGEventField(rawValue: 110)
    private static let motionField = CGEventField(rawValue: 123)
    private static let phaseField = CGEventField(rawValue: 132)
    private static let dockSwipeHIDType: Int64 = 23

    public let senderID: UInt64
    public let motion: Motion
    public let phase: Phase

    public init(senderID: UInt64, motion: Motion, phase: Phase) {
        (self.senderID, self.motion, self.phase) = (senderID, motion, phase)
    }

    public init?(_ event: CGEvent) {
        switch unsafe (
            Self.hidType.map(event.getIntegerValueField),
            Self.motionField.map(event.getIntegerValueField).flatMap(Motion.init(rawValue:)),
            Self.phaseField.map(event.getIntegerValueField).flatMap(Phase.init(rawValue:)),
            event.getIntegerValueField(.eventSourceUnixProcessID),
            CGEventCopyIOHIDEvent,
            IOHIDEventGetSenderID
        ) {
        case (let type?, let motion?, let phase?, 0, let copy?, let senderID?) where event.type == .dockControl && type == Self.dockSwipeHIDType:
            let sender = unsafe copy(event).map { hid in unsafe senderID(hid.takeRetainedValue()) } ?? 0
            switch sender {
            case 0: return nil
            default: self.init(senderID: sender, motion: motion, phase: phase)
            }
        default: return nil
        }
    }
}
