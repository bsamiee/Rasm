internal import Carbon.HIToolbox
public import CoreGraphics
internal import Encoding
public import Errors
internal import Foundation
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

public enum Modifier: String, CaseIterable, Codable, Hashable, Sendable {
    case command
    case shift
    case option
    case control
    case function

    public static let byCode: [CGKeyCode: CGEventFlags] = Dictionary(
        uniqueKeysWithValues: allCases.flatMap { modifier -> [(CGKeyCode, CGEventFlags)] in
            [(modifier.key.code, modifier.key.flag)] + (modifier.rightKey.map { right in [(right.code, right.flag)] } ?? [])
        }
    )

    public var key: (code: CGKeyCode, flag: CGEventFlags, logicalFlag: CGEventFlags, carbon: Int) {
        let (code, logicalFlag, device, carbon): (Int, CGEventFlags, Int32, Int) =
            switch self {
                case .command: (kVK_Command, .maskCommand, NX_DEVICELCMDKEYMASK, cmdKey)
                case .shift: (kVK_Shift, .maskShift, NX_DEVICELSHIFTKEYMASK, shiftKey)
                case .option: (kVK_Option, .maskAlternate, NX_DEVICELALTKEYMASK, optionKey)
                case .control: (kVK_Control, .maskControl, NX_DEVICELCTLKEYMASK, controlKey)
                case .function: (kVK_Function, .maskSecondaryFn, 0, kEventKeyModifierFnMask)
            }
        return (CGKeyCode(code), logicalFlag.union(CGEventFlags(rawValue: UInt64(device))), logicalFlag, carbon)
    }

    public var rightKey: (code: CGKeyCode, flag: CGEventFlags)? {
        switch self {
            case .command: (CGKeyCode(kVK_RightCommand), CGEventFlags.maskCommand.union(CGEventFlags(rawValue: UInt64(NX_DEVICERCMDKEYMASK))))
            case .shift: (CGKeyCode(kVK_RightShift), CGEventFlags.maskShift.union(CGEventFlags(rawValue: UInt64(NX_DEVICERSHIFTKEYMASK))))
            case .option: (CGKeyCode(kVK_RightOption), CGEventFlags.maskAlternate.union(CGEventFlags(rawValue: UInt64(NX_DEVICERALTKEYMASK))))
            case .control: (CGKeyCode(kVK_RightControl), CGEventFlags.maskControl.union(CGEventFlags(rawValue: UInt64(NX_DEVICERCTLKEYMASK))))
            case .function: nil
        }
    }

    var layoutState: UInt32 {
        switch self {
            case .command, .shift, .option, .control: UInt32(key.carbon >> 8)
            case .function: 0
        }
    }
}

public struct ModifierMask: OptionSet, Codable, Hashable, Sendable {
    // --- [BITS]

    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let command = Self(rawValue: 1 << 0)
    public static let shift = Self(rawValue: 1 << 1)
    public static let option = Self(rawValue: 1 << 2)
    public static let control = Self(rawValue: 1 << 3)
    public static let function = Self(rawValue: 1 << 4)
    public static let capsLock = Self(rawValue: 1 << 5)

    // --- [CONVERSION]

    private static let table: [(mask: Self, flag: CGEventFlags, carbon: Int, modifier: Modifier?)] = [
        (.command, .maskCommand, cmdKey, .command),
        (.shift, .maskShift, shiftKey, .shift),
        (.option, .maskAlternate, optionKey, .option),
        (.control, .maskControl, controlKey, .control),
        (.function, .maskSecondaryFn, kEventKeyModifierFnMask, .function),
        (.capsLock, .maskAlphaShift, alphaLock, nil),
    ]

    public init(flags: CGEventFlags) {
        self = Self.table.reduce(into: []) { combined, entry in
            if flags.contains(entry.flag) { combined.insert(entry.mask) }
        }
    }

    public init(carbonModifiers: Int) {
        self = Self.table.reduce(into: []) { combined, entry in
            if carbonModifiers & entry.carbon != 0 { combined.insert(entry.mask) }
        }
    }

    public init(modifiers: some Sequence<Modifier>) {
        self = modifiers.reduce(into: []) { combined, modifier in
            let bit: Self =
                switch modifier {
                    case .command: .command
                    case .shift: .shift
                    case .option: .option
                    case .control: .control
                    case .function: .function
                }
            combined.insert(bit)
        }
    }

    public var cgEventFlags: CGEventFlags {
        Self.table.reduce(into: CGEventFlags()) { flags, entry in
            if contains(entry.mask) { flags.insert(entry.flag) }
        }
    }

    public var carbonModifiers: UInt32 {
        Self.table.reduce(UInt32(0)) { combined, entry in
            contains(entry.mask) ? combined | UInt32(entry.carbon) : combined
        }
    }

    public var modifiers: Set<Modifier> {
        Set(Self.table.compactMap { entry in contains(entry.mask) ? entry.modifier : nil })
    }
}

public struct SidedModifierMask: OptionSet, Codable, Hashable, Sendable {
    // --- [BITS]

    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let leftCommand = Self(rawValue: 1 << 0)
    public static let rightCommand = Self(rawValue: 1 << 1)
    public static let leftShift = Self(rawValue: 1 << 2)
    public static let rightShift = Self(rawValue: 1 << 3)
    public static let leftOption = Self(rawValue: 1 << 4)
    public static let rightOption = Self(rawValue: 1 << 5)
    public static let leftControl = Self(rawValue: 1 << 6)
    public static let rightControl = Self(rawValue: 1 << 7)
    public static let function = Self(rawValue: 1 << 8)
    public static let capsLock = Self(rawValue: 1 << 9)

    public static let command: Self = [.leftCommand, .rightCommand]
    public static let shift: Self = [.leftShift, .rightShift]
    public static let option: Self = [.leftOption, .rightOption]
    public static let control: Self = [.leftControl, .rightControl]

    // --- [CONVERSION]

    private static let table: [(mask: Self, deviceFlag: CGEventFlags, logicalFlag: CGEventFlags, logicalMask: ModifierMask)] = [
        (.leftCommand, CGEventFlags(rawValue: UInt64(NX_DEVICELCMDKEYMASK)), .maskCommand, .command),
        (.rightCommand, CGEventFlags(rawValue: UInt64(NX_DEVICERCMDKEYMASK)), .maskCommand, .command),
        (.leftShift, CGEventFlags(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK)), .maskShift, .shift),
        (.rightShift, CGEventFlags(rawValue: UInt64(NX_DEVICERSHIFTKEYMASK)), .maskShift, .shift),
        (.leftOption, CGEventFlags(rawValue: UInt64(NX_DEVICELALTKEYMASK)), .maskAlternate, .option),
        (.rightOption, CGEventFlags(rawValue: UInt64(NX_DEVICERALTKEYMASK)), .maskAlternate, .option),
        (.leftControl, CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK)), .maskControl, .control),
        (.rightControl, CGEventFlags(rawValue: UInt64(NX_DEVICERCTLKEYMASK)), .maskControl, .control),
        (.function, .maskSecondaryFn, .maskSecondaryFn, .function),
        (.capsLock, .maskAlphaShift, .maskAlphaShift, .capsLock),
    ]

    public init(flags: CGEventFlags) {
        self = Self.table.reduce(into: []) { combined, entry in
            if flags.contains(entry.deviceFlag) { combined.insert(entry.mask) }
        }
    }

    public var cgEventFlags: CGEventFlags {
        Self.table.reduce(into: CGEventFlags()) { flags, entry in
            if contains(entry.mask) {
                flags.insert(entry.deviceFlag)
                flags.insert(entry.logicalFlag)
            }
        }
    }

    public var logical: ModifierMask {
        Self.table.reduce(into: []) { combined, entry in
            if contains(entry.mask) { combined.insert(entry.logicalMask) }
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SystemShortcut: Codable, Hashable, Sendable {
    public let keyCode: CGKeyCode
    public let modifiers: Set<Modifier>

    public var modifierMask: ModifierMask { ModifierMask(modifiers: modifiers) }

    public var carbonModifiers: UInt32 { modifierMask.carbonModifiers }

    public init(keyCode: CGKeyCode, modifiers: Set<Modifier>) {
        (self.keyCode, self.modifiers) = (keyCode, modifiers)
    }

    public init(keyCode: CGKeyCode, modifierMask: ModifierMask) {
        self.init(keyCode: keyCode, modifiers: modifierMask.modifiers)
    }

    public init(keyCode: CGKeyCode, carbonModifiers: Int) {
        self.init(keyCode: keyCode, modifiers: ModifierMask(carbonModifiers: carbonModifiers).modifiers)
    }

    public init?(event: CGEvent) {
        guard event.type == .keyDown,
            let code = CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)),
            code != Key.unmappedCode
        else { return nil }
        self.init(keyCode: code, modifiers: ModifierMask(flags: event.flags).modifiers)
    }
}

public struct Stroke: Equatable, Sendable {
    public enum Text: Equatable, Hashable, Sendable {
        case deadKey
        case unicode(String)
    }

    public let code: CGKeyCode
    public let flags: CGEventFlags
    public let text: Text?

    public init(code: CGKeyCode, flags: CGEventFlags, text: Text?) {
        (self.code, self.flags, self.text) = (code, flags, text)
    }
}

public enum TextSegment: Equatable, Hashable, Sendable {
    case special(Key.Special)
    case unicode(String)
}

public enum Key: Codable, Hashable, Sendable {
    // --- [CONSTANTS]

    public static let unmappedCode: CGKeyCode = 0xFFFF

    // --- [KEYS]

    public enum Special: String, CaseIterable, Codable, Hashable, Sendable {
        case `return`, enter, tab, space, delete, forwardDelete, escape, clear, home, end, pageUp, pageDown, left, right, down, up, help, contextualMenu, eisu, kana
        case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16, f17, f18, f19, f20
        case globe, fn, capsLock, volumeUp, volumeDown, mute

        private static let globeKeyCode = 0xB3
        private static let glyphs: [Int: Self] = Dictionary(
            uniqueKeysWithValues: allCases.compactMap { special in special.codes.glyph.map { glyph in (glyph, special) } }
        )

        public init?(glyph: Int) {
            guard let special = Self.glyphs[glyph] else { return nil }
            self = special
        }

        public init?(character: Character) {
            switch character {
                case "\r\n", "\n", "\r": self = .return
                case "\t": self = .tab
                default: return nil
            }
        }

        public var codes: (key: CGKeyCode, glyph: Int?) {
            let (key, glyph): (Int, Int?) =
                switch self {
                    case .return: (kVK_Return, kMenuReturnGlyph)
                    case .enter: (kVK_ANSI_KeypadEnter, kMenuEnterGlyph)
                    case .tab: (kVK_Tab, kMenuTabRightGlyph)
                    case .space: (kVK_Space, kMenuSpaceGlyph)
                    case .delete: (kVK_Delete, kMenuDeleteLeftGlyph)
                    case .forwardDelete: (kVK_ForwardDelete, kMenuDeleteRightGlyph)
                    case .escape: (kVK_Escape, kMenuEscapeGlyph)
                    case .clear: (kVK_ANSI_KeypadClear, kMenuClearGlyph)
                    case .home: (kVK_Home, kMenuNorthwestArrowGlyph)
                    case .end: (kVK_End, kMenuSoutheastArrowGlyph)
                    case .pageUp: (kVK_PageUp, kMenuPageUpGlyph)
                    case .pageDown: (kVK_PageDown, kMenuPageDownGlyph)
                    case .left: (kVK_LeftArrow, kMenuLeftArrowGlyph)
                    case .right: (kVK_RightArrow, kMenuRightArrowGlyph)
                    case .down: (kVK_DownArrow, kMenuDownArrowGlyph)
                    case .up: (kVK_UpArrow, kMenuUpArrowGlyph)
                    case .help: (kVK_Help, kMenuHelpGlyph)
                    case .contextualMenu: (kVK_ContextualMenu, kMenuContextualMenuGlyph)
                    case .eisu: (kVK_JIS_Eisu, kMenuEisuGlyph)
                    case .kana: (kVK_JIS_Kana, kMenuKanaGlyph)
                    case .f1: (kVK_F1, kMenuF1Glyph)
                    case .f2: (kVK_F2, kMenuF2Glyph)
                    case .f3: (kVK_F3, kMenuF3Glyph)
                    case .f4: (kVK_F4, kMenuF4Glyph)
                    case .f5: (kVK_F5, kMenuF5Glyph)
                    case .f6: (kVK_F6, kMenuF6Glyph)
                    case .f7: (kVK_F7, kMenuF7Glyph)
                    case .f8: (kVK_F8, kMenuF8Glyph)
                    case .f9: (kVK_F9, kMenuF9Glyph)
                    case .f10: (kVK_F10, kMenuF10Glyph)
                    case .f11: (kVK_F11, kMenuF11Glyph)
                    case .f12: (kVK_F12, kMenuF12Glyph)
                    case .f13: (kVK_F13, kMenuF13Glyph)
                    case .f14: (kVK_F14, kMenuF14Glyph)
                    case .f15: (kVK_F15, kMenuF15Glyph)
                    case .f16: (kVK_F16, kMenuF16Glyph)
                    case .f17: (kVK_F17, kMenuF17Glyph)
                    case .f18: (kVK_F18, kMenuF18Glyph)
                    case .f19: (kVK_F19, kMenuF19Glyph)
                    case .f20: (kVK_F20, nil)
                    case .globe: (Self.globeKeyCode, nil)
                    case .fn: (kVK_Function, nil)
                    case .capsLock: (kVK_CapsLock, kMenuCapsLockGlyph)
                    case .volumeUp: (kVK_VolumeUp, nil)
                    case .volumeDown: (kVK_VolumeDown, nil)
                    case .mute: (kVK_Mute, nil)
                }
            return (CGKeyCode(key), glyph)
        }
    }

    case special(Special)
    case character(Character)
    case code(CGKeyCode)

    // --- [CODING]

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let code = try value.decodeIfMatching(CGKeyCode.self) {
            self = .code(code)
            return
        }
        let text = try value.decode(String.self)
        self =
            switch (Special(rawValue: text), text.count) {
                case (.some(let special), _): .special(special)
                case (.none, 1):
                    Special(character: Character(text)).map(Self.special) ?? .character(Character(text))
                case (.none, _):
                    throw DecodingError.dataCorruptedError(in: value, debugDescription: "invalid key \(text.debugDescription)")
            }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
            case .special(let special): try value.encode(special)
            case .character(let character): try value.encode(String(character))
            case .code(let code): try value.encode(code)
        }
    }

    // --- [STROKES]

    public func strokes(holding modifiers: Set<Modifier>, on layout: (Character, Set<Modifier>) -> [Stroke]?) throws(DomainError<KeyLayoutReason>) -> [Stroke] {
        let typed: [Stroke] =
            switch self {
                case .code(let code):
                    [Stroke(code: code, flags: [], text: nil)]
                case .special(let special):
                    [Stroke(code: special.codes.key, flags: [], text: nil)]
                case .character(let character):
                    try Self.characterStrokes(character, holding: modifiers, on: layout)
            }
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return typed.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
    }

    private static func characterStrokes(
        _ character: Character,
        holding modifiers: Set<Modifier>,
        on layout: (Character, Set<Modifier>) -> [Stroke]?,
    ) throws(DomainError<KeyLayoutReason>) -> [Stroke] {
        let mapped: [Stroke]? =
            Special(character: character).map { special in [Stroke(code: special.codes.key, flags: [], text: nil)] }
            ?? layout(character, modifiers)
        return switch (mapped, modifiers.isEmpty) {
            case (let resolved?, _):
                resolved
            case (nil, true):
                String(character).unicodeInputSegments().compactMap { segment in
                    switch segment {
                        case .unicode(let text): Stroke(code: Self.unmappedCode, flags: [], text: .unicode(text))
                        case .special: nil
                    }
                }
            case (nil, false):
                throw DomainError<KeyLayoutReason>(
                    subject: (Modifier.allCases.filter(modifiers.contains).map(\.rawValue) + [String(character)]).joined(separator: "+"),
                    reason: .absent,
                )
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String {
    public func unicodeInputSegments() -> [TextSegment] {
        let utf16UnitLimit = 20
        let tokens: [TextSegment] = flatMap { character -> [TextSegment] in
            switch (Key.Special(character: character), character.utf16.count > utf16UnitLimit) {
                case (let special?, _): [TextSegment.special(special)]
                case (nil, true): character.unicodeScalars.map { scalar in TextSegment.unicode(String(scalar)) }
                case (nil, false): [TextSegment.unicode(String(character))]
            }
        }
        return Array(
            sequence(state: tokens[...]) { pending -> TextSegment? in
                guard let first = pending.first else { return nil }
                pending = pending.dropFirst()
                guard case .unicode(let head) = first else { return first }
                var total = head.utf16.count
                let following = pending.prefix { segment in
                    guard case .unicode(let text) = segment, total + text.utf16.count <= utf16UnitLimit else { return false }
                    total += text.utf16.count
                    return true
                }
                pending = pending.dropFirst(following.count)
                let chunks: [String] =
                    [head]
                    + following.compactMap { segment in
                        switch segment {
                            case .unicode(let text): text
                            case .special: nil
                        }
                    }
                return .unicode(chunks.joined())
            }
        )
    }
}
