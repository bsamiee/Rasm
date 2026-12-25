internal import Algorithms
public import AppKit
internal import Carbon.HIToolbox
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum Key: Codable, Hashable, Sendable {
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
        case missionControl
        case spotlight
        case dictation
        case doNotDisturb
        case globe
        case fn
        case capsLock
        case volumeUp
        case volumeDown
        case mute

        package static let glyphs: [Int: Self] = Dictionary(uniqueKeysWithValues: allCases.compactMap { special in special.codes.glyph.map { glyph in (glyph, special) } })
        public static let byCode: [CGKeyCode: Self] = Dictionary(uniqueKeysWithValues: allCases.map { special in (special.codes.key, special) })
        static let characters: [Character: Self] = Dictionary(
            uniqueKeysWithValues: [("\r\n", .return), ("\n", .return), ("\r", .return), ("\t", .tab)]
                + zip(
                    [.upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end, .pageUp, .pageDown, .deleteForward, .help]
                        + (0..<20).map { offset in NSEvent.SpecialKey(rawValue: NSEvent.SpecialKey.f1.rawValue + offset) },
                    [.up, .down, .left, .right, .home, .end, .pageUp, .pageDown, .forwardDelete, .help] + allCases.drop { special in special != .f1 }.prefix(20)
                ).map { (event: NSEvent.SpecialKey, special: Self) in (Character(event.unicodeScalar), special) })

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
                case .missionControl: (0xA0, nil)
                case .spotlight: (0xB1, nil)
                case .dictation: (0xB0, nil)
                case .doNotDisturb: (0xB2, nil)
                case .globe: (0xB3, nil)
                case .fn: (kVK_Function, nil)
                case .capsLock: (kVK_CapsLock, kMenuCapsLockGlyph)
                case .volumeUp: (kVK_VolumeUp, nil)
                case .volumeDown: (kVK_VolumeDown, nil)
                case .mute: (kVK_Mute, nil)
                }
            return (CGKeyCode(key), glyph)
        }

        var stroke: Stroke { Stroke(code: codes.key) }

        public var synthesizesFunctionModifier: Bool {
            switch self {
            case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20, .missionControl, .spotlight, .dictation, .doNotDisturb, .home, .end,
                .pageUp, .pageDown, .left, .right, .down, .up, .help, .forwardDelete:
                true
            case .return, .enter, .tab, .space, .delete, .escape, .clear, .contextualMenu, .eisu, .kana, .globe, .fn, .capsLock, .volumeUp, .volumeDown, .mute: false
            }
        }
    }

    case special(Special)
    case character(Character)
    case code(CGKeyCode)

    public static let unmappedCode: CGKeyCode = 0xFFFF
    public static let keypad: Set<CGKeyCode> = Set(
        [
            kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9,
            kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadEquals, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus
        ].map { code in CGKeyCode(code) })

    public var followsLayout: Bool {
        switch self {
        case .character: true
        case .special, .code: false
        }
    }

    public init(_ character: Character) { self = Special.characters[character].map(Self.special) ?? .character(character) }

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        let text: String? = try value.decodeIfMatching(String.self)
        let decoded: Self? =
            try value.decodeIfMatching(CGKeyCode.self).map(Self.code) ?? text.flatMap(Special.init(rawValue:)).map(Self.special)
            ?? text.flatMap { (text: String) -> Self? in text.count == 1 ? text.first.map(Self.character) : nil }
        self =
            switch decoded {
            case let key?: key
            case nil: throw DecodingError.dataCorruptedError(in: value, debugDescription: "invalid key \(text ?? "")")
            }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let wire: any Encodable =
            switch self {
            case .special(let special): special
            case .character(let character): String(character)
            case .code(let code): code
            }
        try wire.encode(to: encoder)
    }
}

@MemberwiseInit(.public) public struct Stroke: Equatable, Sendable {
    public enum Text: Equatable, Hashable, Sendable {
        case deadKey
        case unicode(String)
    }

    public var code: CGKeyCode
    public var flags: CGEventFlags = []
    public var text: Text? = nil

    public static func typing(_ text: String, maxUTF16ChunkLength: Int = 20) -> [Self] {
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
                        return chunk.isEmpty ? nil : Self(code: Key.unmappedCode, text: .unicode(chunk.joined()))
                    })
            }
        }
    }
}

@MemberwiseInit(.public) public struct KeyChord: Codable, Hashable, Sendable, CustomStringConvertible {
    @Init(label: "_") public var key: Key
    @Init(label: "_") public var modifiers: Set<Modifier> = []

    public init?(event: NSEvent, functionHeld: Bool = false) {
        switch SystemShortcut(event: event, functionHeld: functionHeld) {
        case let shortcut?:
            let typed = event.characters(byApplyingModifiers: event.modifierFlags.intersection(.command)).flatMap { text in text.count == 1 ? text.first : nil }
            self.init(Key.Special.byCode[shortcut.keyCode].map(Key.special) ?? typed.map { character in Key(character) } ?? .code(shortcut.keyCode), shortcut.modifiers)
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

    package func strokes(on layout: (Character, Set<Modifier>) -> [Stroke]?) throws(KeyboardError) -> [Stroke] {
        let typed: [Stroke]? =
            switch key {
            case .code(let code): [Stroke(code: code)]
            case .special(let special): [special.stroke]
            case .character(let character):
                Key.Special.characters[character].map { special in [special.stroke] } ?? layout(character, modifiers) ?? (modifiers.isEmpty ? Stroke.typing(String(character)) : nil)
            }
        let held = CGEventFlags(modifiers.map(\.key.flag))
        switch typed {
        case let typed?: return typed.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
        case nil: throw .unmapped(self)
        }
    }

    public func strokes(on layout: KeyboardLayout?) throws(KeyboardError) -> [Stroke] { try strokes { character, held in layout?.strokes(typing: character, holding: held) } }

    public func shortcut(on layouts: [KeyboardLayout] = []) throws(KeyboardError) -> SystemShortcut {
        try shortcut(typedBy: layouts.map { layout in { character, held in layout.stroke(forShortcut: character, holding: held) } })
    }

    func shortcut(typedBy layouts: [(Character, Set<Modifier>) -> Stroke?]) throws(KeyboardError) -> SystemShortcut {
        let strokes = try strokes { character, held in layouts.firstNonNil { stroke in stroke(character, held) }.map { [$0] } }
        switch strokes.count == 1 ? strokes[0] : nil {
        case let stroke? where stroke.code != Key.unmappedCode: return SystemShortcut(keyCode: stroke.code, flags: stroke.flags, functionHeld: true)
        default: throw .unmapped(self)
        }
    }
}
