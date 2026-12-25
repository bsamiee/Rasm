public import AppKit
public import CoreGraphics
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

public enum MediaKey: Hashable, Sendable, CaseIterable {
    case volumeUp
    case volumeDown
    case mute
    case brightnessUp
    case brightnessDown
    case illuminationUp
    case illuminationDown
    case illuminationToggle
    case play
    case next
    case previous
    case fastForward
    case rewind
    case eject

    public struct Event: Hashable, Sendable {
        public enum Phase: Hashable, Sendable {
            case pressed
            case repeated
            case released
        }

        public let key: MediaKey
        public let phase: Phase
        public let modifiers: Set<Modifier>

        public init?(_ event: NSEvent) {
            let isMediaKey = event.type == .systemDefined && Int32(event.subtype.rawValue) == NX_SUBTYPE_AUX_CONTROL_BUTTONS
            let (code, state, isRepeat) = isMediaKey ? (event.data1 >> 16 & 0xFFFF, event.data1 >> 8 & 0xFF, event.data1 & 1 == 1) : (-1, 0, false)
            switch (MediaKey.allCases.first { key in key.code == code }, Int32(state)) {
            case (let key?, NX_KEYDOWN): (self.key, phase) = (key, isRepeat ? .repeated : .pressed)
            case (let key?, NX_KEYUP): (self.key, phase) = (key, .released)
            default: return nil
            }
            modifiers = CGEventFlags(event.modifierFlags).modifiers
        }
    }

    public static let eventType = CGEventType(rawValue: UInt32(NX_SYSDEFINED))

    private var code: Int {
        let code =
            switch self {
            case .volumeUp: NX_KEYTYPE_SOUND_UP
            case .volumeDown: NX_KEYTYPE_SOUND_DOWN
            case .mute: NX_KEYTYPE_MUTE
            case .brightnessUp: NX_KEYTYPE_BRIGHTNESS_UP
            case .brightnessDown: NX_KEYTYPE_BRIGHTNESS_DOWN
            case .illuminationUp: NX_KEYTYPE_ILLUMINATION_UP
            case .illuminationDown: NX_KEYTYPE_ILLUMINATION_DOWN
            case .illuminationToggle: NX_KEYTYPE_ILLUMINATION_TOGGLE
            case .play: NX_KEYTYPE_PLAY
            case .next: NX_KEYTYPE_NEXT
            case .previous: NX_KEYTYPE_PREVIOUS
            case .fastForward: NX_KEYTYPE_FAST
            case .rewind: NX_KEYTYPE_REWIND
            case .eject: NX_KEYTYPE_EJECT
            }
        return Int(code)
    }
}
