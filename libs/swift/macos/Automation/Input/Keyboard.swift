import Algorithms
import Carbon.HIToolbox
import CasePaths
import CasePathsCore
import CoreGraphics
import CoreServices
import Encoding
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

let unmappedKeyCode: CGKeyCode = 0xFFFF

// --- [MODELS] --------------------------------------------------------------------------

struct Stroke: Equatable, Sendable {
    enum Text: Equatable, Sendable {
        case deadKey
        case unicode(String)
    }

    let code: CGKeyCode
    let flags: CGEventFlags
    let text: Text?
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

    func strokes(holding modifiers: Set<Modifier>, on layout: (Character, Set<Modifier>) -> [Stroke]?) throws(ApplicationFailure) -> [Stroke] {
        let typed: [Stroke] =
            switch self {
                case .code(let code): [Stroke(code: code, flags: [], text: nil)]
                case .special(let special): [Stroke(code: special.codes.key, flags: [], text: nil)]
                case .character(let character):
                    if let special = Special(character: character) {
                        [Stroke(code: special.codes.key, flags: [], text: nil)]
                    } else if let mapped = layout(character, modifiers) {
                        mapped
                    } else if modifiers.isEmpty {
                        String(character).unicodeInputSegments().compactMap(\.unicode).map { (text: String) -> Stroke in Stroke(code: unmappedKeyCode, flags: [], text: .unicode(text)) }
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

    private let data: Data
    private let keyboardType: CGEventSourceKeyboardType
    private let keyCodes: Range<CGKeyCode>

    @MainActor
    static func current(keyboardType: CGEventSourceKeyboardType) throws(ApplicationFailure) -> Self {
        guard let source = unsafe TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { throw ApplicationFailure(subject: "keyboard layout input source", reason: .absent) }
        let identifier: String =
            unsafe TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map { (property: UnsafeMutableRawPointer) -> String in
                unsafe Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
            } ?? String(describing: source)
        guard let property = unsafe TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { throw ApplicationFailure(subject: identifier, reason: .absent) }
        guard let layout = Self(data: unsafe Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data, keyboardType: keyboardType) else {
            throw ApplicationFailure(subject: identifier, cause: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: kTISPropertyUnicodeKeyLayoutData as String)))
        }
        return layout
    }

    func strokes(typing character: Character, holding modifiers: Set<Modifier>) -> [Stroke]? {
        let lowered: String = character.lowercased()
        let candidates: [Character] = !modifiers.isDisjoint(with: [.command, .control]) && lowered != String(character) ? Array(lowered) + [character] : [character]
        let held: [UInt32] = modifiers.contains(.command) ? [Modifier.command.key.state, 0] : [0]
        return product(candidates, held).firstNonNil { (candidate: Character, state: UInt32) -> [Stroke]? in
            let direct = translations(from: 0, holding: state).lazy
            let composed = direct.filter { (lead: (stroke: Stroke, deadKeyState: UInt32)) -> Bool in lead.stroke.text == .deadKey }.flatMap { (lead: (stroke: Stroke, deadKeyState: UInt32)) in
                translations(from: lead.deadKeyState, holding: state).lazy.map { (press: (stroke: Stroke, deadKeyState: UInt32)) -> [Stroke] in [lead.stroke, press.stroke] }
            }
            return chain(direct.map { (press: (stroke: Stroke, deadKeyState: UInt32)) -> [Stroke] in [press.stroke] }, composed).first { (strokes: [Stroke]) -> Bool in
                strokes.last?.text == .unicode(String(candidate))
            }
        }
    }

    private func translations(from deadKeyState: UInt32, holding held: UInt32) -> some Sequence<(stroke: Stroke, deadKeyState: UInt32)> {
        product([Modifier.shift, .option].combinations(ofCount: 0...), keyCodes).lazy.compactMap { (combination: [Modifier], code: CGKeyCode) -> (stroke: Stroke, deadKeyState: UInt32)? in
            let state: UInt32 = combination.reduce(held) { (state: UInt32, modifier: Modifier) -> UInt32 in state | modifier.key.state }
            let flags = CGEventFlags(combination.map(\.key.flag))
            var next: UInt32 = deadKeyState
            var length: Int = 0
            let output: String? = unsafe data.withUnsafeBytes { (layout: UnsafeRawBufferPointer) -> String? in
                withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { (units: UnsafeMutableBufferPointer<UniChar>) -> String? in
                    let status: OSStatus = unsafe UCKeyTranslate(
                        layout.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self),
                        code,
                        UInt16(kUCKeyActionDown),
                        state,
                        keyboardType,
                        0,
                        &next,
                        units.count,
                        &length,
                        units.baseAddress,
                    )
                    return unsafe status == noErr ? String(decoding: units.prefix(length), as: UTF16.self) : nil
                }
            }
            return switch (output, next) {
                case (.none, _), (.some(""), 0): nil
                case (.some(""), _): (Stroke(code: code, flags: flags, text: .deadKey), next)
                case (.some(let text), _): (Stroke(code: code, flags: flags, text: .unicode(text)), next)
            }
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
    init?(data: Data, keyboardType: CGEventSourceKeyboardType) {
        guard let list = MemoryLayout<UCKeyboardLayout>.offset(of: \.keyboardTypeList),
            let count = data.bytes.loadUnaligned(fromByteOffset: MemoryLayout<UCKeyboardLayout>.offset(of: \.keyboardTypeCount), as: UInt32.self)
        else {
            return nil
        }
        let headers: [UCKeyboardTypeHeader] = (0..<Int(count))
            .map { (index: Int) -> UCKeyboardTypeHeader? in
                let offset: Int = list + index * MemoryLayout<UCKeyboardTypeHeader>.stride
                return data.bytes.loadUnaligned(fromByteOffset: offset, as: UCKeyboardTypeHeader.self)
            }
            .prefix { (header: UCKeyboardTypeHeader?) -> Bool in header != nil }
            .compactMap(\.self)
        guard let header = headers.first(where: { (header: UCKeyboardTypeHeader) -> Bool in header.keyboardTypeFirst <= keyboardType && keyboardType <= header.keyboardTypeLast }) ?? headers.first,
            let size = data.bytes.loadUnaligned(
                fromByteOffset: MemoryLayout<UCKeyToCharTableIndex>.offset(of: \.keyToCharTableSize).map { (field: Int) -> Int in Int(header.keyToCharTableIndexOffset) + field },
                as: UInt16.self,
            )
        else { return nil }
        self.init(data: data, keyboardType: keyboardType, keyCodes: 0..<size)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String {
    func unicodeInputSegments() -> [TextSegment] {
        let bound = Int(UInt16.max)
        let pieces: [TextSegment] = flatMap { (character: Character) -> [TextSegment] in
            switch (Key.Special(character: character), character.utf16.count > bound) {
                case (.some(let special), _): [.special(special)]
                case (.none, false): [.unicode(String(character))]
                case (.none, true): character.unicodeScalars.map { (scalar: Unicode.Scalar) -> TextSegment in .unicode(String(scalar)) }
            }
        }
        let joined: (segments: [TextSegment], run: String, units: Int) = pieces.reduce(into: ([], "", 0)) {
            (joined: inout (segments: [TextSegment], run: Self, units: Int), piece: TextSegment) in
            switch piece {
                case .unicode(let text) where joined.units + text.utf16.count <= bound:
                    joined.run.append(text)
                    joined.units += text.utf16.count
                case .unicode(let text):
                    joined.segments.append(.unicode(joined.run))
                    joined.run = text
                    joined.units = text.utf16.count
                case .special:
                    joined.segments.append(contentsOf: joined.run.isEmpty ? [piece] : [.unicode(joined.run), piece])
                    joined.run = ""
                    joined.units = 0
            }
        }
        return joined.segments + (joined.run.isEmpty ? [] : [.unicode(joined.run)])
    }
}
