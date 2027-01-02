internal import Algorithms
public import AppKit
internal import Carbon.HIToolbox
public import CasePaths
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum Key: Codable, Hashable, Sendable {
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

        public static let byCode: [CGKeyCode: Self] = Dictionary(uniqueKeysWithValues: allCases.map { special in (special.codes.key, special) })
        package static let glyphs: [Int: Self] = Dictionary(uniqueKeysWithValues: allCases.compactMap { special in special.codes.glyph.map { glyph in (glyph, special) } })

        fileprivate static let separators: [Character: Self] = ["\r\n": .return, "\n": .return, "\r": .return, "\t": .tab]

        fileprivate static let characters = separators.merging(
            allCases.compactMap { special in special.mapping.function.map { event in (Character(event.unicodeScalar), special) } }, uniquingKeysWith: { separator, _ in separator })

        public var codes: (key: CGKeyCode, glyph: Int?) {
            let (key, glyph, _) = mapping
            return (CGKeyCode(key), glyph)
        }

        public var synthesizesFunctionModifier: Bool { mapping.function != nil || [.missionControl, .spotlight, .dictation, .doNotDisturb].contains(self) }

        package var isFunctionKey: Bool { mapping.function.map { (NSEvent.SpecialKey.f1.rawValue...NSEvent.SpecialKey.f35.rawValue).contains($0.rawValue) } ?? false }
        var stroke: Stroke { Stroke(code: codes.key) }

        private var mapping: (key: Int, glyph: Int?, function: NSEvent.SpecialKey?) {
            switch self {
            case .return: (kVK_Return, kMenuReturnGlyph, nil)
            case .enter: (kVK_ANSI_KeypadEnter, kMenuEnterGlyph, nil)
            case .tab: (kVK_Tab, kMenuTabRightGlyph, nil)
            case .space: (kVK_Space, kMenuSpaceGlyph, nil)
            case .delete: (kVK_Delete, kMenuDeleteLeftGlyph, nil)
            case .forwardDelete: (kVK_ForwardDelete, kMenuDeleteRightGlyph, .deleteForward)
            case .escape: (kVK_Escape, kMenuEscapeGlyph, nil)
            case .clear: (kVK_ANSI_KeypadClear, kMenuClearGlyph, nil)
            case .home: (kVK_Home, kMenuNorthwestArrowGlyph, .home)
            case .end: (kVK_End, kMenuSoutheastArrowGlyph, .end)
            case .pageUp: (kVK_PageUp, kMenuPageUpGlyph, .pageUp)
            case .pageDown: (kVK_PageDown, kMenuPageDownGlyph, .pageDown)
            case .left: (kVK_LeftArrow, kMenuLeftArrowGlyph, .leftArrow)
            case .right: (kVK_RightArrow, kMenuRightArrowGlyph, .rightArrow)
            case .down: (kVK_DownArrow, kMenuDownArrowGlyph, .downArrow)
            case .up: (kVK_UpArrow, kMenuUpArrowGlyph, .upArrow)
            case .help: (kVK_Help, kMenuHelpGlyph, .help)
            case .contextualMenu: (kVK_ContextualMenu, kMenuContextualMenuGlyph, nil)
            case .eisu: (kVK_JIS_Eisu, kMenuEisuGlyph, nil)
            case .kana: (kVK_JIS_Kana, kMenuKanaGlyph, nil)
            case .f1: (kVK_F1, kMenuF1Glyph, .f1)
            case .f2: (kVK_F2, kMenuF2Glyph, .f2)
            case .f3: (kVK_F3, kMenuF3Glyph, .f3)
            case .f4: (kVK_F4, kMenuF4Glyph, .f4)
            case .f5: (kVK_F5, kMenuF5Glyph, .f5)
            case .f6: (kVK_F6, kMenuF6Glyph, .f6)
            case .f7: (kVK_F7, kMenuF7Glyph, .f7)
            case .f8: (kVK_F8, kMenuF8Glyph, .f8)
            case .f9: (kVK_F9, kMenuF9Glyph, .f9)
            case .f10: (kVK_F10, kMenuF10Glyph, .f10)
            case .f11: (kVK_F11, kMenuF11Glyph, .f11)
            case .f12: (kVK_F12, kMenuF12Glyph, .f12)
            case .f13: (kVK_F13, kMenuF13Glyph, .f13)
            case .f14: (kVK_F14, kMenuF14Glyph, .f14)
            case .f15: (kVK_F15, kMenuF15Glyph, .f15)
            case .f16: (kVK_F16, kMenuF16Glyph, .f16)
            case .f17: (kVK_F17, kMenuF17Glyph, .f17)
            case .f18: (kVK_F18, kMenuF18Glyph, .f18)
            case .f19: (kVK_F19, kMenuF19Glyph, .f19)
            case .f20: (kVK_F20, nil, .f20)
            case .missionControl: (0xA0, nil, nil)
            case .spotlight: (0xB1, nil, nil)
            case .dictation: (0xB0, nil, nil)
            case .doNotDisturb: (0xB2, nil, nil)
            case .globe: (0xB3, nil, nil)
            case .fn: (kVK_Function, nil, nil)
            case .capsLock: (kVK_CapsLock, kMenuCapsLockGlyph, nil)
            case .volumeUp: (kVK_VolumeUp, nil, nil)
            case .volumeDown: (kVK_VolumeDown, nil, nil)
            case .mute: (kVK_Mute, nil, nil)
            }
        }
    }

    case special(Special)
    case character(Character)
    case code(CGKeyCode)

    public static let unmappedCode = CGKeyCode.max

    public static let keypad: Set<CGKeyCode> = Set(
        [
            kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9,
            kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadEquals, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus, kVK_JIS_KeypadComma
        ].map { code in CGKeyCode(code) })

    public init(_ character: Character) { self = Special.characters[character].map(Self.special) ?? .character(character) }

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        let text = try value.decodeIfMatching(String.self)
        self =
            switch try (value.decodeIfMatching(CGKeyCode.self), text.flatMap(Special.init(rawValue:)), text) {
            case (let code?, _, _): .code(code)
            case (_, let special?, _): .special(special)
            case (_, _, let text?) where text.count == 1: .character(Character(text))
            default: throw DecodingError.dataCorruptedError(in: value, debugDescription: "invalid key \(text ?? "")")
            }
    }

    public var followsLayout: Bool {
        switch self {
        case .character(let character): Special.characters[character] == nil
        case .special, .code: false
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

    fileprivate func resolved<Output>(_ stroke: (Stroke) -> Output, typing: (Character) -> Output?) -> Output? {
        switch self {
        case .code(Self.unmappedCode): nil
        case .code(let code): stroke(Stroke(code: code))
        case .special(let special): stroke(special.stroke)
        case .character(let character): Special.characters[character].map { special in stroke(special.stroke) } ?? typing(character)
        }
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
        return text.lazy.chunked(on: { Key.Special.separators[$0] }).flatMap { special, run -> [Self] in
            switch special {
            case let special?: return run.map { _ in special.stroke }
            case nil where run.utf16.prefix(limit).endIndex == run.endIndex: return [Self(code: Key.unmappedCode, text: .unicode(String(run)))]
            case nil:
                let units = run.utf16
                let scalars = run.unicodeScalars
                let end = CollectionOfOne(run.endIndex)
                let starts = run.indices.lazy.flatMap { start in
                    let next = run.index(after: start)
                    let indices = scalars[start..<next].indices
                    return units.distance(from: start, to: next) > limit ? indices : indices.prefix(1)
                }
                let cuts = chain(starts, end).adjacentPairs().lazy.reductions((cut: Optional(run.startIndex), room: limit)) { chunk, piece in
                    let size = units.distance(from: piece.0, to: piece.1)
                    let splits = size > chunk.room && piece.0 != run.startIndex
                    return (splits ? piece.0 : nil, (splits ? limit : chunk.room) - size)
                }.compactMap(\.cut)
                return chain(cuts, end).adjacentPairs().map { start, end in Self(code: Key.unmappedCode, text: .unicode(String(scalars[start..<end]))) }
            }
        }
    }
}

@MemberwiseInit(.public) public struct KeyChord: Codable, Hashable, Sendable, CustomStringConvertible {
    @Init(label: "_") public var key: Key
    @Init(label: "_") public var modifiers: Set<Modifier> = []

    public init?(event: NSEvent, functionHeld: Bool = false) {
        switch SystemShortcut(event: event, functionHeld: functionHeld)?.chord {
        case let chord?:
            switch chord.key {
            case .code(let code) where !Key.keypad.contains(code):
                let typed = event.characters(byApplyingModifiers: event.modifierFlags.intersection(.command))
                self.init(typed.flatMap { text in text.count == 1 ? text.first.map(Key.init) : nil } ?? chord.key, chord.modifiers)
            default: self = chord
            }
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

    public func strokes(on layout: KeyboardLayout?) throws(KeyboardError) -> [Stroke] {
        try strokes { character, held in layout.flatMap { KeyboardLayout.strokes(for: character, holding: held, on: ($0, CollectionOfOne($0))) } }
    }

    package func strokes(on layout: (Character, Set<Modifier>) -> [Stroke]?) throws(KeyboardError) -> [Stroke] {
        let typed = key.resolved({ stroke in [stroke] }, typing: { character in layout(character, modifiers) ?? (modifiers.isEmpty ? Stroke.typing(String(character)) : nil) })
        let resolved = try KeyboardError.require(typed, or: .unmapped(self))
        let held = CGEventFlags(modifiers.lazy.map(\.key.flag))
        return held.isEmpty || resolved.allSatisfy { $0.flags.isSuperset(of: held) }
            ? resolved : resolved.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
    }

    public func shortcut(on layouts: [KeyboardLayout] = []) throws(KeyboardError) -> SystemShortcut { try shortcut(typedBy: layouts.lazy.map { layout in layout.stroke(forShortcut:holding:) }) }

    func shortcut(typedBy layouts: some Sequence<(Character, Set<Modifier>) -> Stroke?>) throws(KeyboardError) -> SystemShortcut {
        let typed = key.resolved({ stroke in stroke }, typing: { character in layouts.firstNonNil { stroke in stroke(character, modifiers) } })
        let resolved = try KeyboardError.require(typed, or: .unmapped(self))
        return SystemShortcut(keyCode: resolved.code, flags: resolved.flags.union(CGEventFlags(modifiers)), functionHeld: true)
    }
}
