public import AppKit
public import CoreGraphics
public import CoreHID
internal import HIDDevices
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

        public static let levels = 16
        public static let fineDivisions = 4

        public let key: MediaKey
        public let phase: Phase
        public let modifiers: Set<Modifier>

        public var resolution: Int { Self.levels * (modifiers.isSuperset(of: [.option, .shift]) ? Self.fineDivisions : 1) }
        public var step: Double { 1 / Double(resolution) }

        public init?(_ event: NSEvent) {
            let data: Int32
            switch event.type {
            case .systemDefined where Int32(event.subtype.rawValue) == NX_SUBTYPE_AUX_CONTROL_BUTTONS: data = Int32(truncatingIfNeeded: event.data1)
            default: return nil
            }
            switch (MediaKey.byCode[data >> 16 & 0xFFFF], data >> 8 & 0xFF) {
            case (let key?, NX_KEYDOWN): (self.key, phase) = (key, data & 1 == 0 ? .pressed : .repeated)
            case (let key?, NX_KEYUP): (self.key, phase) = (key, .released)
            default: return nil
            }
            modifiers = CGEventFlags(event.modifierFlags).modifiers
        }
    }

    public static let eventType = CGEventType(rawValue: UInt32(NX_SYSDEFINED))

    private static let byCode = Dictionary(uniqueKeysWithValues: allCases.lazy.map { ($0.control.code, $0) })
    private static let byUsage: [HIDUsage: Self] = Dictionary(
        uniqueKeysWithValues: allCases.map { ($0.usage, $0) } + [
            (.keyboardOrKeypad(.keyboardVolumeUp), .volumeUp), (.keyboardOrKeypad(.keyboardVolumeDown), .volumeDown), (.keyboardOrKeypad(.keyboardMute), .mute)
        ])

    public init?(usage: HIDUsage) {
        switch Self.byUsage[usage.canonical] {
        case let key?: self = key
        case nil: return nil
        }
    }

    public var usage: HIDUsage { .consumer(control.usage) }

    private var control: (code: Int32, usage: HIDUsage.ConsumerUsage) {
        switch self {
        case .volumeUp: (NX_KEYTYPE_SOUND_UP, .volumeIncrement)
        case .volumeDown: (NX_KEYTYPE_SOUND_DOWN, .volumeDecrement)
        case .mute: (NX_KEYTYPE_MUTE, .mute)
        case .brightnessUp: (NX_KEYTYPE_BRIGHTNESS_UP, .displayBrightnessIncrement)
        case .brightnessDown: (NX_KEYTYPE_BRIGHTNESS_DOWN, .displayBrightnessDecrement)
        case .illuminationUp: (NX_KEYTYPE_ILLUMINATION_UP, .keyboardBrightnessIncrement)
        case .illuminationDown: (NX_KEYTYPE_ILLUMINATION_DOWN, .keyboardBrightnessDecrement)
        case .illuminationToggle: (NX_KEYTYPE_ILLUMINATION_TOGGLE, .keyboardBacklightOOC)
        case .play: (NX_KEYTYPE_PLAY, .playOrPause)
        case .next: (NX_KEYTYPE_NEXT, .scanNextTrack)
        case .previous: (NX_KEYTYPE_PREVIOUS, .scanPreviousTrack)
        case .fastForward: (NX_KEYTYPE_FAST, .fastForward)
        case .rewind: (NX_KEYTYPE_REWIND, .rewind)
        case .eject: (NX_KEYTYPE_EJECT, .eject)
        }
    }
}
