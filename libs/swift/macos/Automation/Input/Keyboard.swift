import Carbon.HIToolbox
import CoreGraphics
import CoreServices
import Encoding
import Foundation
import IOKit.hidsystem
import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

enum Modifier: String, CaseIterable, Codable, Sendable {
    case command
    case shift
    case option
    case control
    case function

    static let byCode: [CGKeyCode: CGEventFlags] = Dictionary(uniqueKeysWithValues: allCases.map { modifier in (modifier.key.code, modifier.key.flag) })

    var key: (code: CGKeyCode, flag: CGEventFlags, logicalFlag: CGEventFlags, carbon: Int) {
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

    fileprivate var layoutState: UInt32 { UInt32(key.carbon >> 8) }
}

// --- [MODELS] --------------------------------------------------------------------------

struct SystemShortcut: Hashable, Sendable {
    let keyCode: CGKeyCode
    let modifiers: Set<Modifier>

    fileprivate init(keyCode: CGKeyCode, carbonModifiers: Int) {
        self.keyCode = keyCode
        modifiers = Set(Modifier.allCases.filter { modifier in carbonModifiers & modifier.key.carbon != 0 })
    }

    init?(event: CGEvent) {
        guard event.type == .keyDown, let code = CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)), code != Key.unmappedCode else { return nil }
        keyCode = code
        let flags = event.flags
        modifiers = Set(Modifier.allCases.filter { modifier in flags.contains(modifier.key.logicalFlag) })
    }
}

struct Stroke: Equatable, Sendable {
    enum Text: Equatable, Sendable {
        case deadKey
        case unicode(String)
    }

    let code: CGKeyCode
    let flags: CGEventFlags
    let text: Text?
}

enum TextSegment: Equatable, Sendable {
    case special(Key.Special)
    case unicode(String)
}

enum Key: Codable, Hashable, Sendable {
    // --- [CONSTANTS]

    static let unmappedCode: CGKeyCode = 0xFFFF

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
        if let code = try value.decodeIfMatching(CGKeyCode.self) {
            self = .code(code)
            return
        }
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
                        String(character).unicodeInputSegments().compactMap { segment -> Stroke? in
                            if case .unicode(let text) = segment { Stroke(code: Self.unmappedCode, flags: [], text: .unicode(text)) } else { nil }
                        }
                    } else {
                        throw ApplicationFailure(subject: (Modifier.allCases.filter(modifiers.contains).map(\.rawValue) + [String(character)]).joined(separator: "+"), reason: .absent)
                    }
            }
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return typed.map { stroke in Stroke(code: stroke.code, flags: stroke.flags.union(held), text: stroke.text) }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

final class KeyboardLayout: Sendable {
    // --- [TYPES]

    private struct CacheKey: Hashable, Sendable {
        let keyboardType: CGEventSourceKeyboardType
        let data: Data
    }

    // --- [CONSTANTS]

    private static let combinations: [(state: UInt32, flags: CGEventFlags)] = [
        (0, []),
        (Modifier.shift.layoutState, Modifier.shift.key.flag),
        (Modifier.option.layoutState, Modifier.option.key.flag),
        (Modifier.shift.layoutState | Modifier.option.layoutState, Modifier.shift.key.flag.union(Modifier.option.key.flag)),
    ]
    private static let cache = Mutex<[CacheKey: KeyboardLayout]>([:])

    // --- [STATE]

    private let data: Data
    private let keyboardType: CGEventSourceKeyboardType
    private let keyCodes: Range<CGKeyCode>
    private let tables = Mutex<[UInt32: [Character: [Stroke]]]>([:])

    init?(data: Data, keyboardType: CGEventSourceKeyboardType) {
        let bytes = data.bytes
        guard let list = MemoryLayout<UCKeyboardLayout>.offset(of: \.keyboardTypeList),
            let countOffset = MemoryLayout<UCKeyboardLayout>.offset(of: \.keyboardTypeCount),
            let count = bytes.loadUnaligned(fromByteOffset: countOffset, as: UInt32.self),
            list <= bytes.byteCount
        else { return nil }
        let stride = MemoryLayout<UCKeyboardTypeHeader>.stride
        let available = min(Int(count), (bytes.byteCount - list) / stride)
        var firstHeader: UCKeyboardTypeHeader?
        var matchedHeader: UCKeyboardTypeHeader?
        for index in 0..<available {
            guard let header = bytes.loadUnaligned(fromByteOffset: list + index * stride, as: UCKeyboardTypeHeader.self) else { break }
            if firstHeader == nil { firstHeader = header }
            if header.keyboardTypeFirst <= keyboardType, keyboardType <= header.keyboardTypeLast {
                matchedHeader = header
                break
            }
        }
        guard let header = matchedHeader ?? firstHeader,
            let tableSizeField = MemoryLayout<UCKeyToCharTableIndex>.offset(of: \.keyToCharTableSize),
            let size = bytes.loadUnaligned(fromByteOffset: Int(header.keyToCharTableIndexOffset) + tableSizeField, as: UInt16.self)
        else { return nil }
        self.data = data
        self.keyboardType = keyboardType
        keyCodes = 0..<size
    }

    // --- [LAYOUT]

    @MainActor
    static func current(keyboardType: CGEventSourceKeyboardType) throws(ApplicationFailure) -> KeyboardLayout {
        guard let source = unsafe TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { throw ApplicationFailure(subject: "keyboard layout input source", reason: .absent) }
        let identifier: String =
            unsafe TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map { (property: UnsafeMutableRawPointer) -> String in
                unsafe Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
            } ?? String(describing: source)
        guard let property = unsafe TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { throw ApplicationFailure(subject: identifier, reason: .absent) }
        let rawData: Data = unsafe Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        let key = CacheKey(keyboardType: keyboardType, data: rawData)
        if let cached = cache.withLock({ cached in cached[key] }) { return cached }
        guard let layout = KeyboardLayout(data: rawData, keyboardType: keyboardType) else {
            throw ApplicationFailure(subject: identifier, cause: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: kTISPropertyUnicodeKeyLayoutData as String)))
        }
        cache.withLock { cached in
            if cached.count >= 16 { cached.removeAll(keepingCapacity: true) }
            cached[key] = layout
        }
        return layout
    }

    func strokes(typing character: Character, holding modifiers: Set<Modifier>) -> [Stroke]? {
        let lowered: String = character.lowercased()
        let candidates: [Character] = !modifiers.isDisjoint(with: [.command, .control]) && lowered != String(character) ? Array(lowered) + [character] : [character]
        let heldStates: [UInt32] = modifiers.contains(.command) ? [Modifier.command.layoutState, 0] : [0]
        for candidate in candidates {
            for state in heldStates {
                if let strokes = table(holding: state)[candidate] { return strokes }
            }
        }
        return nil
    }

    private func table(holding held: UInt32) -> [Character: [Stroke]] {
        if let cached = tables.withLock({ map in map[held] }) { return cached }
        let built = buildTable(holding: held)
        tables.withLock { map in map[held] = built }
        return built
    }

    private func buildTable(holding held: UInt32) -> [Character: [Stroke]] {
        var direct: [Character: [Stroke]] = [:]
        direct.reserveCapacity(256)
        var deadKeys: [(state: UInt32, stroke: Stroke)] = []
        var seenDeadStates: Set<UInt32> = []
        unsafe data.withUnsafeBytes { (layout: UnsafeRawBufferPointer) in
            guard let pointer = unsafe layout.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { (units: UnsafeMutableBufferPointer<UniChar>) in
                for combo in Self.combinations {
                    let modifierState: UInt32 = held | combo.state
                    for code in keyCodes {
                        var next: UInt32 = 0
                        var length: Int = 0
                        let status: OSStatus = unsafe UCKeyTranslate(
                            pointer,
                            code,
                            UInt16(kUCKeyActionDown),
                            modifierState,
                            keyboardType,
                            0,
                            &next,
                            units.count,
                            &length,
                            units.baseAddress,
                        )
                        guard status == noErr else { continue }
                        if length == 0 {
                            if next != 0, seenDeadStates.insert(next).inserted {
                                deadKeys.append((next, Stroke(code: code, flags: combo.flags, text: .deadKey)))
                            }
                        } else {
                            let text = unsafe String(decoding: units.prefix(length), as: UTF16.self)
                            if text.count == 1, let character = text.first, direct[character] == nil {
                                direct[character] = [Stroke(code: code, flags: combo.flags, text: .unicode(text))]
                            }
                        }
                    }
                }
                for dead in deadKeys {
                    for combo in Self.combinations {
                        let modifierState: UInt32 = held | combo.state
                        for code in keyCodes {
                            var next: UInt32 = dead.state
                            var length: Int = 0
                            let status: OSStatus = unsafe UCKeyTranslate(
                                pointer,
                                code,
                                UInt16(kUCKeyActionDown),
                                modifierState,
                                keyboardType,
                                0,
                                &next,
                                units.count,
                                &length,
                                units.baseAddress,
                            )
                            guard status == noErr, length > 0 else { continue }
                            let text = unsafe String(decoding: units.prefix(length), as: UTF16.self)
                            if text.count == 1, let character = text.first, direct[character] == nil {
                                direct[character] = [dead.stroke, Stroke(code: code, flags: combo.flags, text: .unicode(text))]
                            }
                        }
                    }
                }
            }
        }
        return direct
    }

    // --- [HOT_KEYS]

    @MainActor
    static var reservedShortcuts: Set<SystemShortcut> {
        get throws(ApplicationFailure) {
            var listed: Unmanaged<CFArray>?
            let status: OSStatus = unsafe CopySymbolicHotKeys(&listed)
            let entries: [AnyObject]? = unsafe listed?.takeRetainedValue() as? [AnyObject]
            guard status == noErr, let entries else { throw ApplicationFailure(subject: "symbolic hot keys", reason: .foundation(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))) }
            var keys = Set<SystemShortcut>()
            for entry in entries {
                let fields = entry as? [String: Any]
                switch (fields?[kHISymbolicHotKeyEnabled] as? Bool, fields?[kHISymbolicHotKeyCode] as? CGKeyCode, fields?[kHISymbolicHotKeyModifiers] as? Int) {
                    case (false?, _, _): continue
                    case (true?, let code?, let modifiers?): keys.insert(SystemShortcut(keyCode: code, carbonModifiers: modifiers))
                    default:
                        let mismatch = DecodingError.typeMismatch([String: Any].self, DecodingError.Context(codingPath: [], debugDescription: String(describing: entry)))
                        throw ApplicationFailure(subject: "symbolic hot keys", cause: mismatch)
                }
            }
            return keys
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String {
    func unicodeInputSegments() -> [TextSegment] {
        let bound = 20
        var segments: [TextSegment] = []
        var runStart: Index?
        var runUnits = 0

        func flush(to end: Index) {
            guard let start = runStart else { return }
            segments.append(.unicode(String(self[start..<end])))
            runStart = nil
            runUnits = 0
        }

        var index = startIndex
        while index < endIndex {
            let character = self[index]
            let next = self.index(after: index)
            if let special = Key.Special(character: character) {
                flush(to: index)
                segments.append(.special(special))
            } else {
                let units = character.utf16.count
                if units > bound {
                    flush(to: index)
                    var scalarChunk = ""
                    var scalarUnits = 0
                    for scalar in character.unicodeScalars {
                        let width = scalar.utf16.count
                        if scalarUnits + width > bound, !scalarChunk.isEmpty {
                            segments.append(.unicode(scalarChunk))
                            scalarChunk = ""
                            scalarUnits = 0
                        }
                        scalarChunk.unicodeScalars.append(scalar)
                        scalarUnits += width
                    }
                    if !scalarChunk.isEmpty { segments.append(.unicode(scalarChunk)) }
                } else if runUnits + units > bound {
                    flush(to: index)
                    runStart = index
                    runUnits = units
                } else {
                    if runStart == nil { runStart = index }
                    runUnits += units
                }
            }
            index = next
        }
        flush(to: endIndex)
        return segments
    }
}
