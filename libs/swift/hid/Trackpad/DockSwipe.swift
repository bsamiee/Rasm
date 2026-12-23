public import CoreGraphics
internal import MacOSSPI

// --- [TYPES] ---------------------------------------------------------------------------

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

    private static let dockControlEventType = CGEventType(rawValue: 30)
    private static let hidType = CGEventField(rawValue: 110)
    private static let motionField = CGEventField(rawValue: 123)
    private static let phaseField = CGEventField(rawValue: 132)
    private static let dockSwipeHIDType: Int64 = 23

    public let senderID: UInt64
    public let motion: Motion
    public let phase: Phase

    public init(senderID: UInt64, motion: Motion, phase: Phase) { (self.senderID, self.motion, self.phase) = (senderID, motion, phase) }

    public init?(_ event: CGEvent) {
        let type = Self.hidType.map(event.getIntegerValueField)
        let motion = Self.motionField.map(event.getIntegerValueField).flatMap(Motion.init(rawValue:))
        let phase = Self.phaseField.map(event.getIntegerValueField).flatMap(Phase.init(rawValue:))
        let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
        let sender: UInt64 =
            switch unsafe (CGEventCopyIOHIDEvent, IOHIDEventGetSenderID) {
            case (let copy?, let readSender?) where event.type == Self.dockControlEventType && type == Self.dockSwipeHIDType && sourcePID == 0:
                unsafe copy(event).map { hid in unsafe readSender(hid.takeRetainedValue()) } ?? 0
            default: 0
            }
        switch (sender, motion, phase) {
        case (let id, let motion?, let phase?) where id != 0: self.init(senderID: id, motion: motion, phase: phase)
        default: return nil
        }
    }
}
