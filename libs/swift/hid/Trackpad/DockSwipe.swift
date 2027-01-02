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

        public func matches(_ event: TouchRecognizer.Event) -> Bool {
            switch self {
            case .horizontal: event.gesture == .swipe && event.axis == .horizontal
            case .vertical: event.gesture == .swipe && event.axis == .vertical
            case .pinch: event.gesture == .pinch
            }
        }
    }

    public static let eventType: CGEventType = .dockControl

    public let senderID: UInt64
    public let motion: Motion
    public let phase: GesturePhase
    @Init(default: 0) public let progress: Double
    @Init(default: SIMD2<Double>.zero) public let velocity: SIMD2<Double>

    public init?(_ event: CGEvent) {
        func senderID() -> UInt64? {
            var id: UInt64 = 0
            return unsafe event.copyHIDEvent()?.getSenderID(&id) == .success ? id : nil
        }
        self.init(event, senderID: senderID())
    }

    init?(_ event: CGEvent, senderID: @autoclosure () -> UInt64?) {
        let hardware = event.type == Self.eventType && event.getIntegerValueField(.gestureHIDType) == kIOHIDEventTypeDockSwipe && event.getIntegerValueField(.eventSourceUnixProcessID) == 0
        let motion = hardware ? Motion(rawValue: event.getIntegerValueField(.gestureSwipeMotion)) : nil
        let raw = motion.flatMap { _ in CGGesturePhase.RawValue(exactly: event.getIntegerValueField(.gesturePhase)) }
        let phase = raw.flatMap(CGGesturePhase.init(rawValue:)).flatMap(GesturePhase.init(gesture:))
        switch (motion, phase, phase.flatMap { _ in senderID() }) {
        case (let motion?, let phase?, let sender?) where sender != 0:
            self.init(
                senderID: sender, motion: motion, phase: phase, progress: event.getDoubleValueField(.gestureSwipeProgress),
                velocity: SIMD2(event.getDoubleValueField(.gestureSwipeVelocityX), event.getDoubleValueField(.gestureSwipeVelocityY)))
        default: return nil
        }
    }
}
