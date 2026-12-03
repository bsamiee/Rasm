import CAutomation
import Carbon.HIToolbox
import CoreGraphics
import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

enum Modifier: String, CaseIterable, Codable, Sendable {
    case command
    case shift
    case option
    case control
    case function

    var key: (code: CGKeyCode, flag: CGEventFlags, state: UInt32) {
        let (code, flag, device, carbon): (Int, CGEventFlags, Int32, Int) =
            switch self {
                case .command: (kVK_Command, .maskCommand, NX_DEVICELCMDKEYMASK, cmdKey)
                case .shift: (kVK_Shift, .maskShift, NX_DEVICELSHIFTKEYMASK, shiftKey)
                case .option: (kVK_Option, .maskAlternate, NX_DEVICELALTKEYMASK, optionKey)
                case .control: (kVK_Control, .maskControl, NX_DEVICELCTLKEYMASK, controlKey)
                case .function: (kVK_Function, .maskSecondaryFn, 0, kEventKeyModifierFnMask)
            }
        return (CGKeyCode(code), flag.union(CGEventFlags(rawValue: UInt64(device))), UInt32(carbon >> 8))
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct Stroke: Equatable, Sendable {
    let code: CGKeyCode
    let flags: CGEventFlags
    let text: String?
}

enum Key: Codable, Hashable, Sendable {
    // --- [KEYS]

    enum Special: String, CaseIterable, Codable, Sendable {
        case `return`, enter, tab, space, delete, forwardDelete, escape, clear, home, end, pageUp, pageDown, left, right, down, up, help, contextualMenu, eisu, kana
        case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16, f17, f18, f19

        private static let glyphs: [Int: Self] = Dictionary(uniqueKeysWithValues: allCases.map { special in (special.codes.glyph, special) })

        init?(glyph: Int) {
            guard let special = Self.glyphs[glyph] else { return nil }
            self = special
        }

        var codes: (key: CGKeyCode, glyph: Int) {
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

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        do { self = .code(try value.decode(CGKeyCode.self)) } catch DecodingError.typeMismatch {
            let text = try value.decode(String.self)
            switch (Special(rawValue: text), text.count) {
                case (.some(let special), _): self = .special(special)
                case (.none, 1): self = .character(Character(text))
                case (.none, _):
                    throw DecodingError.dataCorruptedError(
                        in: value,
                        debugDescription: "\(text.debugDescription) is not one character, a key code number, or one of \(Special.allCases.map(\.rawValue).formatted(.list(type: .or)))",
                    )
            }
        }
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
            case .special(let special): try value.encode(special)
            case .character(let character): try value.encode(String(character))
            case .code(let code): try value.encode(code)
        }
    }

    // --- [STROKES]

    func strokes(holding modifiers: Set<Modifier>, on layout: KeyboardLayout) -> [Stroke] {
        let typed: [Stroke]
        switch self {
            case .code(let code): typed = [Stroke(code: code, flags: [], text: nil)]
            case .special(let special): typed = [Stroke(code: special.codes.key, flags: [], text: nil)]
            case .character(let character):
                let shown: [Character] = (modifiers.isDisjoint(with: [.command, .control]) ? [] : Array(character.lowercased())) + [character]
                let tables: [[Character: [Stroke]]] = layout.strokes.filter { held, _ in held.isSubset(of: modifiers) }.sorted { first, second in first.key.count > second.key.count }.map(\.value)
                let found: [Stroke]? = shown.lazy.compactMap { name in tables.lazy.compactMap { table in table[name] }.first }.first
                typed = found ?? [Stroke(code: 0, flags: [], text: String(character))]
        }
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return typed.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct KeyboardLayout: Sendable {
    // --- [LAYOUT]

    @MainActor
    private static var kept: (source: String?, keyboardType: CGEventSourceKeyboardType, layout: Self)?

    let strokes: [Set<Modifier>: [Character: [Stroke]]]

    @MainActor
    static func current(keyboardType: CGEventSourceKeyboardType) -> Self {
        let source: String? = CKeyboardLayout.currentSourceID()
        if let kept, kept.source == source, kept.keyboardType == keyboardType { return kept.layout }
        let native = CKeyboardLayout.current(forKeyboardType: keyboardType)
        let tables: [Set<Modifier>: [Character: [Stroke]]] = native.mappings.reduce(into: [:]) { built, mapping in
            guard mapping.text.count == 1 else { return }
            let held: Set<Modifier> = mapping.requiresCommand ? [.command] : []
            let character = Character(mapping.text)
            let lead: [Stroke] = mapping.hasLeadStroke ? [Stroke(code: mapping.leadKeyCode, flags: CGEventFlags(rawValue: mapping.leadEventFlags), text: "")] : []
            let strokes: [Stroke] = lead + [Stroke(code: mapping.keyCode, flags: CGEventFlags(rawValue: mapping.eventFlags), text: mapping.text)]
            let shortest: [Stroke] = built[held]?[character] ?? strokes
            built[held, default: [:]][character] = strokes.count < shortest.count ? strokes : shortest
        }
        let layout = Self(strokes: tables)
        kept = (native.sourceID, keyboardType, layout)
        return layout
    }

    // --- [HOT_KEYS]

    @MainActor
    static var symbolicHotKeys: Set<SIMD2<Int>> {
        get throws(ApplicationFailure) {
            let result = copySymbolicHotKeys()
            guard result.status == noErr else { throw ApplicationFailure(subject: "Symbolic hot keys", reason: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(result.status)))) }
            let carbon: Int = Modifier.allCases.reduce(kEventKeyModifierFnMask) { mask, modifier in mask | Int(modifier.key.state) << 8 }
            return Set(result.hotKeys.compactMap { key in key.enabled ? SIMD2(Int(key.keyCode), Int(key.modifiers) & carbon) : nil })
        }
    }
}
