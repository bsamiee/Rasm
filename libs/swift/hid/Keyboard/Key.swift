internal import Algorithms
public import AppKit
internal import Carbon.HIToolbox
public import CoreGraphics
internal import Encoding
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

public enum Modifier: String, CaseIterable, Codable, Hashable, Sendable {
    case command
    case shift
    case option
    case control
    case function

    package static let byCode: [CGKeyCode: CGEventFlags] = Dictionary(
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

    package var key: (code: CGKeyCode, flag: CGEventFlags, logicalFlag: CGEventFlags, carbon: UInt32) {
        let (mask, left, _) = traits
        return (CGKeyCode(left.code), left.side.cgEventFlags, mask.cgEventFlags, mask.carbonModifiers)
    }

    package var rightKey: (code: CGKeyCode, flag: CGEventFlags)? { traits.right.map { right in (CGKeyCode(right.code), right.side.cgEventFlags) } }

    public var mask: ModifierMask { traits.mask }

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
    fileprivate static let supported = Self(table.lazy.map(\.mask))

    public init(flags: CGEventFlags) { self.init(Self.table.lazy.filter { row in flags.contains(row.flag) }.map(\.mask)) }

    public init(carbonModifiers: Int) {
        let sided: [(Int, Self)] = [(rightShiftKey, .shift), (rightOptionKey, .option), (rightControlKey, .control)]
        self.init(Self.table.lazy.filter { row in carbonModifiers & row.carbon != 0 }.map(\.mask) + sided.compactMap { bit, mask in carbonModifiers & bit != 0 ? mask : nil })
    }

    public init(modifiers: some Sequence<Modifier>) { self.init(modifiers.lazy.map(\.mask)) }

    public var cgEventFlags: CGEventFlags { CGEventFlags(Self.table.lazy.filter { row in contains(row.mask) }.map(\.flag)) }

    public var carbonModifiers: UInt32 { Self.table.lazy.filter { row in contains(row.mask) }.reduce(0) { carbon, row in carbon | UInt32(row.carbon) } }

    var layoutState: UInt32 { (carbonModifiers >> 8) & 0xFF }

    public var modifiers: Set<Modifier> { Set(Modifier.allCases.lazy.filter { modifier in contains(modifier.mask) }) }
}

package struct SidedModifierMask: OptionSet, Codable, Hashable, Sendable {
    // --- [BITS]

    package let rawValue: UInt16

    package init(rawValue: UInt16) { self.rawValue = rawValue }

    package static let leftCommand = Self(rawValue: 1 << 0)
    package static let rightCommand = Self(rawValue: 1 << 1)
    package static let leftShift = Self(rawValue: 1 << 2)
    package static let rightShift = Self(rawValue: 1 << 3)
    package static let leftOption = Self(rawValue: 1 << 4)
    package static let rightOption = Self(rawValue: 1 << 5)
    package static let leftControl = Self(rawValue: 1 << 6)
    package static let rightControl = Self(rawValue: 1 << 7)
    package static let function = Self(rawValue: 1 << 8)
    package static let capsLock = Self(rawValue: 1 << 9)

    package static let command: Self = [.leftCommand, .rightCommand]
    package static let shift: Self = [.leftShift, .rightShift]
    package static let option: Self = [.leftOption, .rightOption]
    package static let control: Self = [.leftControl, .rightControl]

    // --- [CONVERSION]

    private static let table: [(mask: Self, device: CGEventFlags, logical: ModifierMask)] =
        ([
            (.leftCommand, NX_DEVICELCMDKEYMASK, .command), (.rightCommand, NX_DEVICERCMDKEYMASK, .command), (.leftShift, NX_DEVICELSHIFTKEYMASK, .shift),
            (.rightShift, NX_DEVICERSHIFTKEYMASK, .shift), (.leftOption, NX_DEVICELALTKEYMASK, .option), (.rightOption, NX_DEVICERALTKEYMASK, .option), (.leftControl, NX_DEVICELCTLKEYMASK, .control),
            (.rightControl, NX_DEVICERCTLKEYMASK, .control), (.function, NX_SECONDARYFNMASK, .function), (.capsLock, NX_ALPHASHIFTMASK, .capsLock)
        ] as [(Self, Int32, ModifierMask)]).map { mask, device, logical in (mask, CGEventFlags(rawValue: UInt64(device)), logical) }

    package init(flags: CGEventFlags) { self.init(Self.table.lazy.filter { row in flags.contains(row.device) }.map(\.mask)) }

    package var cgEventFlags: CGEventFlags { CGEventFlags(Self.table.lazy.filter { row in contains(row.mask) }.map { row in row.device.union(row.logical.cgEventFlags) }) }

    package var logical: ModifierMask { ModifierMask(Self.table.lazy.filter { row in contains(row.mask) }.map(\.logical)) }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SystemShortcut: Codable, Hashable, Sendable {
    // --- [IDENTITY]

    public let keyCode: CGKeyCode
    public let modifierMask: ModifierMask

    public var modifiers: Set<Modifier> { modifierMask.modifiers }

    public var chord: KeyChord { KeyChord(Key.Special.byCode[keyCode].map(Key.special) ?? .code(keyCode), modifiers) }

    public init(keyCode: CGKeyCode, modifiers: Set<Modifier> = []) { self.init(keyCode: keyCode, modifierMask: ModifierMask(modifiers: modifiers)) }

    public init(keyCode: CGKeyCode, modifierMask: ModifierMask) { (self.keyCode, self.modifierMask) = (keyCode, modifierMask.intersection(.supported)) }

    // --- [EVENTS]

    public init(nativeKeyCode keyCode: CGKeyCode, modifierMask: ModifierMask, functionHeld: Bool = false) {
        let synthesized = Key.Special.byCode[keyCode]?.synthesizesFunctionModifier == true
        let normalized = synthesized && !functionHeld ? modifierMask.subtracting(.function) : modifierMask
        self.init(keyCode: keyCode, modifierMask: normalized)
    }

    public init?(event: NSEvent, functionHeld: Bool = false) {
        switch event.type {
        case .keyDown, .keyUp: self.init(nativeKeyCode: event.keyCode, modifierMask: ModifierMask(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))), functionHeld: functionHeld)
        default: return nil
        }
    }

    package init?(event: NSEvent, heldModifiers: SidedModifierMask) { self.init(event: event, functionHeld: heldModifiers.contains(.function)) }

    public init?(event: CGEvent, functionHeld: Bool = false) {
        let code: CGKeyCode? =
            switch event.type {
            case .keyDown, .keyUp: CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode))
            default: nil
            }
        switch code {
        case let code? where code != Key.unmappedCode: self.init(nativeKeyCode: code, modifierMask: ModifierMask(flags: event.flags), functionHeld: functionHeld)
        default: return nil
        }
    }

    public func matchesEvent(_ event: Self) -> Bool {
        let flags = modifierMask.contains(.capsLock) ? event.modifierMask : event.modifierMask.subtracting(.capsLock)
        return (keyCode, modifierMask) == (event.keyCode, flags)
    }

    // --- [CODING]

    private enum CodingKeys: CodingKey {
        case keyCode
        case modifiers
        case capsLock
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let (keyCode, modifiers, capsLock) = try DecodingError.converting(at: decoder.codingPath) {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            return (
                try values.decode(CGKeyCode.self, forKey: .keyCode), try ModifierMask(modifiers: values.decode(Set<Modifier>.self, forKey: .modifiers)),
                try values.decodeIfPresent(Bool.self, forKey: .capsLock) == true
            )
        }
        self.init(keyCode: keyCode, modifierMask: capsLock ? modifiers.union(.capsLock) : modifiers)
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(keyCode, forKey: .keyCode)
            try values.encode(modifiers, forKey: .modifiers)
            try values.encodeIfPresent(modifierMask.contains(.capsLock) ? true : nil, forKey: .capsLock)
        }
    }
}

public struct Stroke: Equatable, Sendable {
    // --- [STROKE]

    public enum Text: Equatable, Hashable, Sendable {
        case deadKey
        case unicode(String)
    }

    public let code: CGKeyCode
    public let flags: CGEventFlags
    public let text: Text?

    public init(code: CGKeyCode, flags: CGEventFlags = [], text: Text? = nil) { (self.code, self.flags, self.text) = (code, flags, text) }

    // --- [TYPING]

    public static let defaultTypingChunkUTF16Length = 20

    public static func typing(_ text: String, maxUTF16ChunkLength: Int = defaultTypingChunkUTF16Length) -> [Self] {
        let limit = max(1, maxUTF16ChunkLength)
        let pieces: [String] = text.flatMap { (character: Character) -> [String] in character.utf16.count > limit ? character.unicodeScalars.map { scalar in String(scalar) } : [String(character)] }
        let runs: [(special: Key.Special?, run: ArraySlice<String>)] = pieces.chunked(on: { (piece: String) -> Key.Special? in piece.first.flatMap { character in Key.Special.characters[character] } })
        return runs.flatMap { (special: Key.Special?, run: ArraySlice<String>) -> [Self] in
            switch special {
            case let special?: run.map { _ in special.stroke }
            case nil:
                Array(
                    sequence(state: run) { remaining in
                        let units = remaining.lazy.map(\.utf16.count).reductions(0, +).dropFirst()
                        let chunk = zip(remaining, units).prefix { _, count in count <= limit }.map(\.0)
                        remaining = remaining.dropFirst(chunk.count)
                        return chunk.isEmpty ? nil : Self(code: Key.unmappedCode, flags: [], text: .unicode(chunk.joined()))
                    })
            }
        }
    }
}

public enum Key: Codable, Hashable, Sendable {
    // --- [KEYS]

    public enum Special: String, CaseIterable, Codable, Hashable, Sendable {
        case `return`
        case enter
        case tab
        case space
        case delete
        case forwardDelete
        case escape
        case clear
        case home
        case end
        case pageUp
        case pageDown
        case left
        case right
        case down
        case up
        case help
        case contextualMenu
        case eisu
        case kana
        case f1
        case f2
        case f3
        case f4
        case f5
        case f6
        case f7
        case f8
        case f9
        case f10
        case f11
        case f12
        case f13
        case f14
        case f15
        case f16
        case f17
        case f18
        case f19
        case f20
        case globe
        case fn
        case capsLock
        case volumeUp
        case volumeDown
        case mute

        package static let glyphs: [Int: Self] = Dictionary(uniqueKeysWithValues: allCases.compactMap { special in special.codes.glyph.map { glyph in (glyph, special) } })
        public static let byCode: [CGKeyCode: Self] = Dictionary(uniqueKeysWithValues: allCases.map { special in (special.codes.key, special) })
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

        public var synthesizesFunctionModifier: Bool {
            switch self {
            case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20, .home, .end, .pageUp, .pageDown, .left, .right, .down, .up, .help,
                .forwardDelete:
                true
            case .return, .enter, .tab, .space, .delete, .escape, .clear, .contextualMenu, .eisu, .kana, .globe, .fn, .capsLock, .volumeUp, .volumeDown, .mute: false
            }
        }
    }

    case special(Special)
    case character(Character)
    case code(CGKeyCode)

    public static let unmappedCode: CGKeyCode = 0xFFFF

    public init(_ character: Character) { self = Special.characters[character].map(Self.special) ?? .character(character) }

    // --- [CODING]

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let value = try decoder.singleValueContainer()
            let text: String? = try value.decodeIfMatching(String.self)
            let decoded: Self? =
                try value.decodeIfMatching(CGKeyCode.self).map(Self.code) ?? text.flatMap(Special.init(rawValue:)).map(Self.special)
                ?? text.flatMap { (text: String) -> Self? in text.count == 1 ? text.first.map(Self.character) : nil }
            return switch decoded {
            case let key?: key
            case nil: throw DecodingError.dataCorruptedError(in: value, debugDescription: "invalid key \(text ?? "")")
            }
        }
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        let wire: any Encodable =
            switch self {
            case .special(let special): special
            case .character(let character): String(character)
            case .code(let code): code
            }
        try EncodingError.converting(self, at: encoder.codingPath) { try wire.encode(to: encoder) }
    }
}

public struct KeyChord: Codable, Hashable, Sendable, CustomStringConvertible {
    // --- [CHORD]

    public let key: Key
    public let modifiers: Set<Modifier>

    public init(_ key: Key, _ modifiers: Set<Modifier> = []) { (self.key, self.modifiers) = (key, modifiers) }

    public init?(event: NSEvent, functionHeld: Bool = false) {
        switch SystemShortcut(event: event, functionHeld: functionHeld) {
        case let shortcut?:
            let key: Key =
                switch Key.Special.byCode[shortcut.keyCode] {
                case let special?: .special(special)
                case nil:
                    switch event.characters(byApplyingModifiers: event.modifierFlags.intersection(.command)) {
                    case let text? where text.count == 1: text.first.map { Key($0) } ?? .code(shortcut.keyCode)
                    default: .code(shortcut.keyCode)
                    }
                }
            self.init(key, shortcut.modifiers)
        case nil: return nil
        }
    }

    public var description: String {
        let named: String =
            switch key {
            case .special(let special): special.rawValue
            case .character(let character): String(character)
            case .code(let code): "code \(code)"
            }
        return (Modifier.allCases.filter(modifiers.contains).map(\.rawValue) + [named]).joined(separator: "+")
    }

    // --- [RESOLUTION]

    package func strokes(on layout: (Character, Set<Modifier>) -> [Stroke]?) throws(KeyboardError) -> [Stroke] {
        let typed: [Stroke] =
            switch key {
            case .code(let code): [Stroke(code: code, flags: [], text: nil)]
            case .special(let special): [special.stroke]
            case .character(let character):
                switch Key.Special.characters[character].map({ (special: Key.Special) -> [Stroke] in [special.stroke] }) ?? layout(character, modifiers)
                    ?? (modifiers.isEmpty ? Stroke.typing(String(character)) : nil)
                {
                case let mapped?: mapped
                case nil: throw KeyboardError(.unmapped(self))
                }
            }
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return typed.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
    }

    public func strokes(on layout: KeyboardLayout?) throws(KeyboardError) -> [Stroke] { try strokes { character, held in layout?.strokes(typing: character, holding: held) } }

    public func shortcut(on layout: KeyboardLayout? = nil) throws(KeyboardError) -> SystemShortcut {
        let strokes = try strokes { character, held in layout?.stroke(forShortcut: character, holding: held).map { [$0] } }
        return switch (strokes.first, strokes.dropFirst().first) {
        case (let stroke?, nil) where stroke.code != Key.unmappedCode && stroke.text != .deadKey: SystemShortcut(keyCode: stroke.code, modifierMask: ModifierMask(flags: stroke.flags))
        case (_?, nil), (_?, _?), (nil, _): throw KeyboardError(.unmapped(self))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEvent { package var systemShortcut: SystemShortcut? { type == .keyDown ? SystemShortcut(event: self) : nil } }
