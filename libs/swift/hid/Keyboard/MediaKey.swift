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
            let data: Int32
            switch event.type {
            case .systemDefined where Int32(event.subtype.rawValue) == NX_SUBTYPE_AUX_CONTROL_BUTTONS: data = Int32(truncatingIfNeeded: event.data1)
            default: return nil
            }
            switch (MediaKey.keys[data >> 16 & 0xFFFF], data >> 8 & 0xFF, data & 1) {
            case (let key?, NX_KEYDOWN, 0): (self.key, phase) = (key, .pressed)
            case (let key?, NX_KEYDOWN, _): (self.key, phase) = (key, .repeated)
            case (let key?, NX_KEYUP, _): (self.key, phase) = (key, .released)
            default: return nil
            }
            modifiers = CGEventFlags(event.modifierFlags).modifiers
        }
    }

    public static let eventType = CGEventType(rawValue: UInt32(NX_SYSDEFINED))

    private static let keys: [Int32: Self] = [
        NX_KEYTYPE_SOUND_UP: .volumeUp, NX_KEYTYPE_SOUND_DOWN: .volumeDown, NX_KEYTYPE_MUTE: .mute, NX_KEYTYPE_BRIGHTNESS_UP: .brightnessUp, NX_KEYTYPE_BRIGHTNESS_DOWN: .brightnessDown,
        NX_KEYTYPE_ILLUMINATION_UP: .illuminationUp, NX_KEYTYPE_ILLUMINATION_DOWN: .illuminationDown, NX_KEYTYPE_ILLUMINATION_TOGGLE: .illuminationToggle, NX_KEYTYPE_PLAY: .play,
        NX_KEYTYPE_NEXT: .next, NX_KEYTYPE_PREVIOUS: .previous, NX_KEYTYPE_FAST: .fastForward, NX_KEYTYPE_REWIND: .rewind, NX_KEYTYPE_EJECT: .eject
    ]
}
