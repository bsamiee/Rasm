internal import Carbon.HIToolbox
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

public enum Modifier: String, CaseIterable, Codable, Hashable, Sendable {
    case command
    case shift
    case option
    case control
    case function

    public static let byCode: [CGKeyCode: CGEventFlags] = Dictionary(uniqueKeysWithValues: allCases.map { modifier in (modifier.key.code, modifier.key.flag) })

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

    var layoutState: UInt32 { UInt32(key.carbon >> 8) }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SystemShortcut: Codable, Hashable, Sendable {
    public let keyCode: CGKeyCode
    public let modifiers: Set<Modifier>

    public var carbonModifiers: UInt32 {
        modifiers.reduce(UInt32(0)) { combined, modifier in combined | UInt32(modifier.key.carbon) }
    }

    public init(keyCode: CGKeyCode, modifiers: Set<Modifier>) {
        (self.keyCode, self.modifiers) = (keyCode, modifiers)
    }

    public init(keyCode: CGKeyCode, carbonModifiers: Int) {
        self.init(
            keyCode: keyCode,
            modifiers: Set(Modifier.allCases.filter { modifier in carbonModifiers & modifier.key.carbon != 0 }),
        )
    }

    public init?(event: CGEvent) {
        guard event.type == .keyDown,
            let code = CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)),
            code != Key.unmappedCode
        else { return nil }
        let flags = event.flags
        self.init(
            keyCode: code,
            modifiers: Set(Modifier.allCases.filter { modifier in flags.contains(modifier.key.logicalFlag) }),
        )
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
        case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16, f17, f18, f19

        private static let glyphs: [Int: Self] = Dictionary(uniqueKeysWithValues: allCases.map { special in (special.codes.glyph, special) })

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

        public var codes: (key: CGKeyCode, glyph: Int) {
            let (key, glyph): (Int, Int) =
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
        switch (Special(rawValue: text), text.count) {
            case (.some(let special), _):
                self = .special(special)
            case (.none, 1):
                let character = Character(text)
                self = Special(character: character).map(Self.special) ?? .character(character)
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

    public func strokes(holding modifiers: Set<Modifier>, on layout: (Character, Set<Modifier>) -> [Stroke]?) throws(KeyLayoutError) -> [Stroke] {
        let typed: [Stroke]
        switch self {
            case .code(let code):
                typed = [Stroke(code: code, flags: [], text: nil)]
            case .special(let special):
                typed = [Stroke(code: special.codes.key, flags: [], text: nil)]
            case .character(let character):
                let mapped: [Stroke]? =
                    Special(character: character).map { special in [Stroke(code: special.codes.key, flags: [], text: nil)] }
                    ?? layout(character, modifiers)
                switch (mapped, modifiers.isEmpty) {
                    case (let resolved?, _):
                        typed = resolved
                    case (nil, true):
                        typed = String(character).unicodeInputSegments().compactMap { segment in
                            switch segment {
                                case .unicode(let text): Stroke(code: Self.unmappedCode, flags: [], text: .unicode(text))
                                case .special: nil
                            }
                        }
                    case (nil, false):
                        throw KeyLayoutError(
                            subject: (Modifier.allCases.filter(modifiers.contains).map(\.rawValue) + [String(character)]).joined(separator: "+"),
                            reason: .absent,
                        )
                }
        }
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return typed.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String {
    public func unicodeInputSegments() -> [TextSegment] {
        let utf16UnitLimit = 20
        let tokens: [TextSegment] = flatMap { character in
            if let special = Key.Special(character: character) {
                [TextSegment.special(special)]
            } else if character.utf16.count > utf16UnitLimit {
                character.unicodeScalars.map { scalar in TextSegment.unicode(String(scalar)) }
            } else {
                [TextSegment.unicode(String(character))]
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
                        guard case .unicode(let text) = segment else { return nil }
                        return text
                    }
                return .unicode(chunks.joined())
            }
        )
    }
}
