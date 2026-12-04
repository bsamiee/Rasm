import CAutomation
import Carbon.HIToolbox
import CasePaths
import CasePathsCore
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

// --- [CONSTANTS] -----------------------------------------------------------------------

private let maxUnicodeChunkUTF16Units = 20
let unmappedKeyCode: CGKeyCode = 0xFFFF

// --- [MODELS] --------------------------------------------------------------------------

struct Stroke: Equatable, Sendable {
    let code: CGKeyCode
    let flags: CGEventFlags
    let text: String?
}

@CasePathable
@dynamicMemberLookup
enum TextSegment: Equatable, Sendable {
    case special(Key.Special)
    case unicode(String)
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

        init?(character: Character) {
            switch character {
                case "\r\n", "\n", "\r": self = .return
                case "\t": self = .tab
                default: return nil
            }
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
                case (.none, 1):
                    let character = Character(text)
                    self = Special(character: character).map(Self.special) ?? .character(character)
                case (.none, _):
                    throw DecodingError.dataCorruptedError(in: value, debugDescription: "invalid key \(text.debugDescription)")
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

    func strokes(holding modifiers: Set<Modifier>, on layout: KeyboardLayout) throws(ApplicationFailure) -> [Stroke] {
        let typed: [Stroke] =
            switch self {
                case .code(let code): [Stroke(code: code, flags: [], text: nil)]
                case .special(let special): [Stroke(code: special.codes.key, flags: [], text: nil)]
                case .character(let character):
                    if let special = Special(character: character) {
                        [Stroke(code: special.codes.key, flags: [], text: nil)]
                    } else if let mapped = layout.lookup(character, holding: modifiers) {
                        mapped
                    } else if modifiers.isEmpty {
                        String(character).unicodeInputSegments().compactMap(\.unicode).map { (text: String) -> Stroke in Stroke(code: unmappedKeyCode, flags: [], text: text) }
                    } else {
                        throw ApplicationFailure(subject: (Modifier.allCases.filter(modifiers.contains).map(\.rawValue) + [String(character)]).joined(separator: "+"), reason: .absent)
                    }
            }
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return typed.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct KeyboardLayout: Sendable {
    // --- [LAYOUT]

    private enum Backing: Sendable {
        case unicode(UnicodeKeyLayout)
        case table([Set<Modifier>: [Character: [Stroke]]])
    }

    private let backing: Backing

    static func current(keyboardType: CGEventSourceKeyboardType) async throws(ApplicationFailure) -> Self {
        try await SelectedInputSource.shared.layout(keyboardType: keyboardType).value.get()
    }

    @concurrent
    fileprivate static func parse(_ data: Data, keyboardType: CGEventSourceKeyboardType, source: String) async -> Result<Self, ApplicationFailure> {
        guard let layout = UnicodeKeyLayout(data: data, keyboardType: keyboardType) else {
            let malformed = DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: kTISPropertyUnicodeKeyLayoutData as String))
            return .failure(ApplicationFailure(subject: source, cause: malformed))
        }
        return .success(Self(backing: .unicode(layout)))
    }

    func lookup(_ character: Character, holding modifiers: Set<Modifier>) -> [Stroke]? {
        let commandOrControl = !modifiers.isDisjoint(with: [.command, .control])
        let lowered: String = commandOrControl ? character.lowercased() : ""
        let candidates: [Character] = commandOrControl && lowered != String(character) ? Array(lowered) + [character] : [character]
        switch backing {
            case .table(let strokes):
                let tables: [[Character: [Stroke]]] = strokes.filter { held, _ in held.isSubset(of: modifiers) }
                    .sorted { first, second in first.key.count > second.key.count }.map(\.value)
                return candidates.lazy.compactMap { name in tables.lazy.compactMap { table in table[name] }.first }.first
            case .unicode(let layout):
                let commandHeld = modifiers.contains(.command)
                for candidate in candidates {
                    let text = String(candidate)
                    var strokes: [Stroke] = []
                    layout.enumerateKeystrokes(typing: text, command: commandHeld) { code, flags in strokes.append(Stroke(code: code, flags: flags, text: "")) }
                    guard let typed = strokes.popLast() else { continue }
                    return strokes + [Stroke(code: typed.code, flags: typed.flags, text: text)]
                }
                return nil
        }
    }

    // --- [HOT_KEYS]

    @MainActor
    static var symbolicHotKeys: Set<SIMD2<Int>> {
        get throws(ApplicationFailure) {
            var listed: Unmanaged<CFArray>?
            let status: OSStatus = unsafe CopySymbolicHotKeys(&listed)
            let entries: [AnyObject]? = unsafe listed?.takeRetainedValue() as? [AnyObject]
            guard status == noErr, let entries else { throw ApplicationFailure(subject: "symbolic hot keys", reason: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))) }
            let carbon: Int = Modifier.allCases.reduce(kEventKeyModifierFnMask) { mask, modifier in mask | Int(modifier.key.state) << 8 }
            let keys: [SIMD2<Int>?] = try entries.map { (entry: AnyObject) throws(ApplicationFailure) -> SIMD2<Int>? in
                guard let fields = entry as? [String: Any], let enabled = fields[kHISymbolicHotKeyEnabled] as? Bool, let code = fields[kHISymbolicHotKeyCode] as? Int,
                    let modifiers = fields[kHISymbolicHotKeyModifiers] as? Int
                else {
                    let mismatch = DecodingError.typeMismatch([String: Any].self, DecodingError.Context(codingPath: [], debugDescription: String(describing: entry)))
                    throw ApplicationFailure(subject: "symbolic hot keys", cause: mismatch)
                }
                return enabled ? SIMD2(code, modifiers & carbon) : nil
            }
            return Set(keys.compactMap(\.self))
        }
    }
}

extension KeyboardLayout {
    init(strokes: [Set<Modifier>: [Character: [Stroke]]]) {
        self.init(backing: .table(strokes))
    }
}

@MainActor
private final class SelectedInputSource {
    static let shared = SelectedInputSource()

    private var held: (keyboardType: CGEventSourceKeyboardType, data: Data, layout: Task<Result<KeyboardLayout, ApplicationFailure>, Never>)?

    func layout(keyboardType: CGEventSourceKeyboardType) throws(ApplicationFailure) -> Task<Result<KeyboardLayout, ApplicationFailure>, Never> {
        guard let source = unsafe TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { throw ApplicationFailure(subject: "keyboard layout input source", reason: .absent) }
        let identifier: String =
            unsafe TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map { (property: UnsafeMutableRawPointer) -> String in
                unsafe Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
            } ?? String(describing: source)
        guard let property = unsafe TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { throw ApplicationFailure(subject: identifier, reason: .absent) }
        let data: Data = unsafe Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        if let held, held.keyboardType == keyboardType, held.data == data { return held.layout }
        let layout: Task<Result<KeyboardLayout, ApplicationFailure>, Never> = Task { await KeyboardLayout.parse(data, keyboardType: keyboardType, source: identifier) }
        held = (keyboardType, data, layout)
        return layout
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String {
    func unicodeInputSegments() -> [TextSegment] {
        var segments: [TextSegment] = []
        var buffer = ""
        var bufferUnits = 0
        func flush() {
            guard !buffer.isEmpty else { return }
            segments.append(.unicode(buffer))
            buffer.removeAll(keepingCapacity: true)
            bufferUnits = 0
        }
        for character in self {
            if let special = Key.Special(character: character) {
                flush()
                segments.append(.special(special))
            } else {
                let units = character.utf16.count
                if units > maxUnicodeChunkUTF16Units {
                    flush()
                    for scalar in character.unicodeScalars {
                        let scalarUnits = scalar.utf16.count
                        if bufferUnits + scalarUnits > maxUnicodeChunkUTF16Units { flush() }
                        buffer.unicodeScalars.append(scalar)
                        bufferUnits += scalarUnits
                    }
                } else {
                    if bufferUnits + units > maxUnicodeChunkUTF16Units { flush() }
                    buffer.append(character)
                    bufferUnits += units
                }
            }
        }
        flush()
        return segments
    }
}
