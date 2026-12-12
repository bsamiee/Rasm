internal import Carbon.HIToolbox
public import CoreGraphics
internal import Encoding
public import Errors
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

public enum Modifier: String, CaseIterable, Codable, Hashable, Sendable {
    case command, shift, option, control, function

    public static let byCode: [CGKeyCode: CGEventFlags] = Dictionary(
        uniqueKeysWithValues: allCases.flatMap { modifier -> [(CGKeyCode, CGEventFlags)] in
            [modifier.traits.left, modifier.traits.right].compactMap { key in key.map { key in (CGKeyCode(key.code), key.side.cgEventFlags) } }
        })

    private var traits: (mask: ModifierMask, left: (code: Int, side: SidedModifierMask), right: (code: Int, side: SidedModifierMask)?) {
        switch self {
        case .command: (.command, (kVK_Command, .leftCommand), (kVK_RightCommand, .rightCommand))
        case .shift: (.shift, (kVK_Shift, .leftShift), (kVK_RightShift, .rightShift))
        case .option: (.option, (kVK_Option, .leftOption), (kVK_RightOption, .rightOption))
        case .control: (.control, (kVK_Control, .leftControl), (kVK_RightControl, .rightControl))
        case .function: (.function, (kVK_Function, .function), nil)
        }
    }

    public var key: (code: CGKeyCode, flag: CGEventFlags, logicalFlag: CGEventFlags) {
        let (mask, left, _) = traits
        return (CGKeyCode(left.code), left.side.cgEventFlags, mask.cgEventFlags)
    }

    public var rightKey: (code: CGKeyCode, flag: CGEventFlags)? { traits.right.map { right in (CGKeyCode(right.code), right.side.cgEventFlags) } }

    var mask: ModifierMask { traits.mask }

    var layoutState: UInt32 { mask.carbonModifiers >> 8 & 0xFF }
}

public struct ModifierMask: OptionSet, Codable, Hashable, Sendable {
    // --- [BITS]

    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let command = Self(rawValue: 1 << 0)
    public static let shift = Self(rawValue: 1 << 1)
    public static let option = Self(rawValue: 1 << 2)
    public static let control = Self(rawValue: 1 << 3)
    public static let function = Self(rawValue: 1 << 4)
    public static let capsLock = Self(rawValue: 1 << 5)

    // --- [CONVERSION]

    private static let table: [(mask: Self, flag: CGEventFlags, carbon: Int)] = [
        (.command, .maskCommand, cmdKey), (.shift, .maskShift, shiftKey), (.option, .maskAlternate, optionKey), (.control, .maskControl, controlKey),
        (.function, .maskSecondaryFn, kEventKeyModifierFnMask), (.capsLock, .maskAlphaShift, alphaLock)
    ]

    public init(flags: CGEventFlags) { self.init(Self.table.lazy.filter { row in flags.contains(row.flag) }.map(\.mask)) }

    public init(carbonModifiers: Int) { self.init(Self.table.lazy.filter { row in carbonModifiers & row.carbon != 0 }.map(\.mask)) }

    public init(modifiers: some Sequence<Modifier>) { self.init(modifiers.lazy.map(\.mask)) }

    public var cgEventFlags: CGEventFlags { CGEventFlags(Self.table.lazy.filter { row in contains(row.mask) }.map(\.flag)) }

    public var carbonModifiers: UInt32 { Self.table.lazy.filter { row in contains(row.mask) }.reduce(0) { carbon, row in carbon | UInt32(row.carbon) } }

    public var modifiers: Set<Modifier> { Set(Modifier.allCases.lazy.filter { modifier in contains(modifier.mask) }) }
}

public struct SidedModifierMask: OptionSet, Codable, Hashable, Sendable {
    // --- [BITS]

    public let rawValue: UInt16

    public init(rawValue: UInt16) { self.rawValue = rawValue }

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

    private static let table: [(mask: Self, device: CGEventFlags, logical: ModifierMask)] =
        ([
            (.leftCommand, NX_DEVICELCMDKEYMASK, .command), (.rightCommand, NX_DEVICERCMDKEYMASK, .command), (.leftShift, NX_DEVICELSHIFTKEYMASK, .shift),
            (.rightShift, NX_DEVICERSHIFTKEYMASK, .shift), (.leftOption, NX_DEVICELALTKEYMASK, .option), (.rightOption, NX_DEVICERALTKEYMASK, .option), (.leftControl, NX_DEVICELCTLKEYMASK, .control),
            (.rightControl, NX_DEVICERCTLKEYMASK, .control), (.function, NX_SECONDARYFNMASK, .function), (.capsLock, NX_ALPHASHIFTMASK, .capsLock)
        ] as [(Self, Int32, ModifierMask)]).map { mask, device, logical in (mask, CGEventFlags(rawValue: UInt64(device)), logical) }

    public init(flags: CGEventFlags) { self.init(Self.table.lazy.filter { row in flags.contains(row.device) }.map(\.mask)) }

    public var cgEventFlags: CGEventFlags { CGEventFlags(Self.table.lazy.filter { row in contains(row.mask) }.map { row in row.device.union(row.logical.cgEventFlags) }) }

    public var logical: ModifierMask { ModifierMask(Self.table.lazy.filter { row in contains(row.mask) }.map(\.logical)) }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SystemShortcut: Codable, Hashable, Sendable {
    public let keyCode: CGKeyCode
    public let modifiers: Set<Modifier>

    public var modifierMask: ModifierMask { ModifierMask(modifiers: modifiers) }

    public init(keyCode: CGKeyCode, modifiers: Set<Modifier>) { (self.keyCode, self.modifiers) = (keyCode, modifiers) }

    public init(keyCode: CGKeyCode, modifierMask: ModifierMask) { self.init(keyCode: keyCode, modifiers: modifierMask.modifiers) }
}

public struct Stroke: Equatable, Sendable {
    public enum Text: Equatable, Hashable, Sendable {
        case deadKey
        case unicode(String)
    }

    public let code: CGKeyCode
    public let flags: CGEventFlags
    public let text: Text?

    public init(code: CGKeyCode, flags: CGEventFlags, text: Text?) { (self.code, self.flags, self.text) = (code, flags, text) }
}

public enum Key: Codable, Hashable, Sendable {
    // --- [KEYS]

    public enum Special: String, CaseIterable, Codable, Hashable, Sendable {
        case `return`, enter, tab, space, delete, forwardDelete, escape, clear, home, end, pageUp, pageDown, left, right, down, up, help, contextualMenu, eisu, kana
        case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16, f17, f18, f19, f20
        case globe, fn, capsLock, volumeUp, volumeDown, mute

        public static let glyphs: [Int: Self] = Dictionary(uniqueKeysWithValues: allCases.compactMap { special in special.codes.glyph.map { glyph in (glyph, special) } })
        static let characters: [Character: Self] = ["\r\n": .return, "\n": .return, "\r": .return, "\t": .tab]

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
                case .globe: (0xB3, nil)
                case .fn: (kVK_Function, nil)
                case .capsLock: (kVK_CapsLock, kMenuCapsLockGlyph)
                case .volumeUp: (kVK_VolumeUp, nil)
                case .volumeDown: (kVK_VolumeDown, nil)
                case .mute: (kVK_Mute, nil)
                }
            return (CGKeyCode(key), glyph)
        }

        var stroke: Stroke { Stroke(code: codes.key, flags: [], text: nil) }
    }

    case special(Special)
    case character(Character)
    case code(CGKeyCode)

    public static let unmappedCode: CGKeyCode = 0xFFFF

    public init(_ character: Character) { self = Special.characters[character].map(Self.special) ?? .character(character) }

    // --- [CODING]

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        let (code, text) = (try value.decodeIfMatching(CGKeyCode.self), try value.decodeIfMatching(String.self))
        self =
            switch (code, text.flatMap(Special.init(rawValue:)), text.flatMap { text in text.count == 1 ? text.first : nil }) {
            case (let code?, _, _): .code(code)
            case (nil, let special?, _): .special(special)
            case (nil, nil, let character?): Self(character)
            case (nil, nil, nil): throw DecodingError.dataCorruptedError(in: value, debugDescription: "invalid key \(text ?? "")")
            }
    }

    public func encode(to encoder: any Encoder) throws {
        let wire: any Encodable =
            switch self {
            case .special(let special): special
            case .character(let character): String(character)
            case .code(let code): code
            }
        try wire.encode(to: encoder)
    }

    // --- [STROKES]

    public func strokes(holding modifiers: Set<Modifier>, on layout: (Character, Set<Modifier>) -> [Stroke]?) throws(DomainError<KeyLayoutReason>) -> [Stroke] {
        let typed: [Stroke] =
            switch self {
            case .code(let code): [Stroke(code: code, flags: [], text: nil)]
            case .special(let special): [special.stroke]
            case .character(let character):
                switch (Special.characters[character].map { special in [special.stroke] } ?? layout(character, modifiers), modifiers.isEmpty) {
                case (let mapped?, _): mapped
                case (nil, true): Stroke.typing(String(character))
                case (nil, false):
                    throw DomainError<KeyLayoutReason>(subject: (Modifier.allCases.filter(modifiers.contains).map(\.rawValue) + [String(character)]).joined(separator: "+"), reason: .absent)
                }
            }
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return typed.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Stroke {
    public static func typing(_ text: String) -> [Self] {
        let limit = 20
        return text.lazy.flatMap { (character: Character) -> [Self] in
            Key.Special.characters[character].map { special in [special.stroke] }
                ?? (character.utf16.count > limit ? character.unicodeScalars.map { scalar in String(scalar) } : [String(character)]).map { chunk in
                    Self(code: Key.unmappedCode, flags: [], text: .unicode(chunk))
                }
        }.reduce(into: [Self]()) { strokes, stroke in
            let (merged, next): (Int, Self) =
                switch (strokes.last?.text, stroke.text) {
                case (.unicode(let head), .unicode(let tail)) where head.utf16.count + tail.utf16.count <= limit: (1, Self(code: Key.unmappedCode, flags: [], text: .unicode(head + tail)))
                case (_, _): (0, stroke)
                }
            strokes.replaceSubrange((strokes.endIndex - merged)..., with: CollectionOfOne(next))
        }
    }
}

extension CGEvent {
    public var systemShortcut: SystemShortcut? {
        switch (type, CGKeyCode(exactly: getIntegerValueField(.keyboardEventKeycode))) {
        case (.keyDown, let code?) where code != Key.unmappedCode: SystemShortcut(keyCode: code, modifierMask: ModifierMask(flags: flags))
        case (_, _): nil
        }
    }
}
