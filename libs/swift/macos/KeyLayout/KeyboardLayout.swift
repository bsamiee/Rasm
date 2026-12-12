internal import Algorithms
internal import Carbon.HIToolbox
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Encoding
package import Errors
package import Foundation
internal import Host

// --- [MODELS] --------------------------------------------------------------------------

package struct KeyboardLayout: Sendable {
    // --- [TRANSLATION]

    private enum Output {
        case character(Character)
        case deadKey(UInt32)
    }

    private let tables: [(held: Set<Modifier>, table: [Character: [Stroke]])]

    package init(data: Data, keyboardType: CGEventSourceKeyboardType) throws(DecodingError) {
        let bytes = data.bytes
        let headerStride = MemoryLayout<UCKeyboardTypeHeader>.stride
        let masks = (test: UInt16(kUCKeyOutputTestForIndexMask), state: UInt16(kUCKeyOutputStateIndexMask), index: UInt16(kUCKeyOutputGetIndexMask))
        try bytes.field(\UCKeyboardLayout.keyLayoutHeaderFormat, of: 0) { format in format == kUCKeyLayoutHeaderFormat }
        try bytes.field(\UCKeyboardLayout.keyLayoutFeatureInfoOffset, of: 0) { offset in
            offset == 0
                || bytes.subtable(\UCKeyLayoutFeatureInfo.keyLayoutFeatureInfoFormat, kUCKeyLayoutFeatureInfoFormat, at: offset)
                    && bytes.element(\UCKeyLayoutFeatureInfo.maxOutputStringLength, of: offset) != nil
        }
        let count = try bytes.field(\UCKeyboardLayout.keyboardTypeCount, of: 0) { count in count > 0 && Int(count) <= bytes.byteCount / headerStride }
        let ranges = try (0..<Int(count)).map { (index: Int) throws(DecodingError) -> (first: UInt32, last: UInt32) in
            (
                try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyboardTypeFirst, of: index * headerStride),
                try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyboardTypeLast, of: index * headerStride)
            )
        }
        let header = (ranges.firstIndex { range in range.first <= keyboardType && keyboardType <= range.last } ?? 0) * headerStride
        let states = try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyStateRecordsIndexOffset, of: header) { offset in
            offset == 0 || bytes.subtable(\UCKeyStateRecordsIndex.keyStateRecordsIndexFormat, kUCKeyStateRecordsIndexFormat, at: offset)
        }
        let records =
            try states == 0
            ? 0
            : Int(
                bytes.field(\UCKeyStateRecordsIndex.keyStateRecordCount, of: states) { count in
                    (0..<Int(count)).allSatisfy { index in
                        bytes.element(\UCKeyStateRecordsIndex.keyStateRecordOffsets, of: states, at: index).map { (record: UInt32) -> Bool in
                            switch (bytes.element(\UCKeyStateRecord.stateEntryCount, of: record).map(Int.init), bytes.element(\UCKeyStateRecord.stateEntryFormat, of: record).map(Int.init)) {
                            case (.some(0), .some): true
                            case (.some(let entries), .some(kUCKeyStateEntryTerminalFormat)):
                                bytes.fits(\UCKeyStateRecord.stateEntryData, of: record, length: entries * MemoryLayout<UCKeyStateEntryTerminal>.stride)
                            case (.some(let entries), .some(kUCKeyStateEntryRangeFormat)):
                                bytes.fits(\UCKeyStateRecord.stateEntryData, of: record, length: entries * MemoryLayout<UCKeyStateEntryRange>.stride)
                            case (.some, .some), (nil, _), (_, nil): false
                            }
                        } ?? false
                    }
                })
        let characters = try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyToCharTableIndexOffset, of: header) { offset in
            bytes.subtable(\UCKeyToCharTableIndex.keyToCharTableIndexFormat, kUCKeyToCharTableIndexFormat, at: offset)
        }
        let keyCount = try bytes.field(\UCKeyToCharTableIndex.keyToCharTableSize, of: characters) { size in size > 0 }
        let tableCount = try bytes.field(\UCKeyToCharTableIndex.keyToCharTableCount, of: characters) { count in
            count > 0
                && (0..<Int(count)).allSatisfy { index in
                    bytes.element(\UCKeyToCharTableIndex.keyToCharTableOffsets, of: characters, at: index).map { (table: UInt32) -> Bool in
                        (0..<Int(keyCount)).allSatisfy { key in
                            bytes.loadUnaligned(fromByteOffset: Int(table) + key * MemoryLayout<UCKeyOutput>.stride, as: UCKeyOutput.self).map { output in
                                output & masks.test != masks.state || Int(output & masks.index) < records
                            } ?? false
                        }
                    } ?? false
                }
        }
        let modifiers = try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyModifiersToTableNumOffset, of: header) { offset in
            bytes.subtable(\UCKeyModifiersToTableNum.keyModifiersToTableNumFormat, kUCKeyModifiersToTableNumFormat, at: offset)
        }
        try bytes.field(\UCKeyModifiersToTableNum.defaultTableNum, of: modifiers) { table in UInt32(table) < tableCount }
        try bytes.field(\UCKeyModifiersToTableNum.modifiersCount, of: modifiers) { count in
            (0..<Int(count)).allSatisfy { index in bytes.element(\UCKeyModifiersToTableNum.tableNum, of: modifiers, at: index).map { table in UInt32(table) < tableCount } ?? false }
        }
        try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyStateTerminatorsOffset, of: header) { offset in
            offset == 0
                || bytes.subtable(\UCKeyStateTerminators.keyStateTerminatorsFormat, kUCKeyStateTerminatorsFormat, at: offset)
                    && bytes.element(\UCKeyStateTerminators.keyStateTerminatorCount, of: offset).map { count in
                        bytes.fits(\UCKeyStateTerminators.keyStateTerminators, of: offset, length: Int(count) * MemoryLayout<UCKeyCharSeq>.stride)
                    } ?? false
        }
        try bytes.field(\UCKeyboardLayout.keyboardTypeList.keySequenceDataIndexOffset, of: header) { offset in
            offset == 0
                || bytes.subtable(\UCKeySequenceDataIndex.keySequenceDataIndexFormat, kUCKeySequenceDataIndexFormat, at: offset)
                    && bytes.element(\UCKeySequenceDataIndex.charSequenceCount, of: offset).map { (count: UInt16) -> Bool in
                        let bounds = (0...Int(count)).compactMap { index in bytes.element(\UCKeySequenceDataIndex.charSequenceOffsets, of: offset, at: index).map(Int.init) }
                        return bounds.count == Int(count) + 1
                            && position(of: \UCKeySequenceDataIndex.charSequenceOffsets, in: 0, at: bounds.count).map { end in
                                ([end] + bounds + [bytes.byteCount - Int(offset)]).adjacentPairs().allSatisfy { lower, upper in lower <= upper }
                            } ?? false
                    } ?? false
        }
        tables = ([[.command], []] as [Set<Modifier>]).map { (held: Set<Modifier>) -> (held: Set<Modifier>, table: [Character: [Stroke]]) in
            let inputs: [(code: CGKeyCode, state: UInt32, flags: CGEventFlags)] = product([Modifier.shift, .option].combinations(ofCount: 0...), 0..<keyCount).map { combo, code in
                (code, held.union(combo).map(\.layoutState).reduce(0, |), CGEventFlags(combo.map(\.key.flag)))
            }
            let direct: [(strokes: [Stroke], output: Output)] = inputs.compactMap { input in Self.translate(input, after: (0, []), in: data, keyboardType) }
            let composed: [(strokes: [Stroke], output: Output)] = direct.compactMap { strokes, output -> (state: UInt32, strokes: [Stroke])? in
                switch output {
                case .deadKey(let state): (state, strokes)
                case .character: nil
                }
            }.uniqued(on: \.state).flatMap { dead in inputs.compactMap { input in Self.translate(input, after: dead, in: data, keyboardType) } }
            let entries: [(Character, [Stroke])] = (direct + composed).compactMap { strokes, output in
                switch output {
                case .character(let character): (character, strokes)
                case .deadKey: nil
                }
            }
            return (held, Dictionary(entries) { first, _ in first })
        }
    }

    package func strokes(typing character: Character, holding modifiers: Set<Modifier>) -> [Stroke]? {
        let candidates: [Character] = Array(modifiers.isDisjoint(with: [.command, .control]) ? "" : character.lowercased()) + [character]
        let layers = tables.filter { layer in layer.held.isSubset(of: modifiers) }
        return candidates.firstNonNil { candidate in layers.firstNonNil { layer in layer.table[candidate] } }
    }

    private static func translate(
        _ input: (code: CGKeyCode, state: UInt32, flags: CGEventFlags), after dead: (state: UInt32, strokes: [Stroke]), in data: Data, _ keyboardType: CGEventSourceKeyboardType
    ) -> (strokes: [Stroke], output: Output)? {
        let (status, next, text) = unsafe data.withUnsafeBytes { (layout: UnsafeRawBufferPointer) -> (OSStatus, UInt32, String) in
            withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { (units: UnsafeMutableBufferPointer<UniChar>) -> (OSStatus, UInt32, String) in
                var next = dead.state
                var length = 0
                let status = unsafe UCKeyTranslate(
                    layout.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self), input.code, UInt16(kUCKeyActionDown), input.state, keyboardType, 0, &next, units.count, &length,
                    units.baseAddress)
                return unsafe (status, next, String(decoding: units.prefix(length), as: UTF16.self))
            }
        }
        let produced: (text: Stroke.Text, output: Output)? =
            switch (text.first, text.dropFirst().first) {
            case (let character?, nil) where status == noErr: (.unicode(text), .character(character))
            case (nil, nil) where status == noErr && next != 0: (.deadKey, .deadKey(next))
            case (_?, nil), (nil, nil), (_, _?): nil
            }
        return produced.map { typed, output in (dead.strokes + CollectionOfOne(Stroke(code: input.code, flags: input.flags, text: typed)), output) }
    }

    // --- [INPUT_SOURCES]

    package enum Source: Sendable {
        case selected
        case asciiCapable
    }

    private struct CacheKey: Hashable {
        let data: Data
        let keyboardType: CGEventSourceKeyboardType
    }

    @MainActor private static var cache = BoundedCache<CacheKey, Self>(capacity: 16)

    @MainActor package static func current(
        keyboardType: CGEventSourceKeyboardType = CGEventSourceKeyboardType(LMGetKbdType()), from source: Source = .selected
    ) throws(DomainError<KeyLayoutReason>) -> Self {
        let copied: TISInputSource? =
            switch source {
            case .selected: unsafe TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
            case .asciiCapable: unsafe TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
            }
        let input: TISInputSource =
            switch copied {
            case let input?: input
            case nil: throw .init(subject: "keyboard layout input source", reason: .absent)
            }
        let identifier = (input[property: kTISPropertyInputSourceID] as CFString?).map { (name: CFString) in name as String } ?? String(describing: input)
        let data: Data =
            switch input[property: kTISPropertyUnicodeKeyLayoutData] as CFData? {
            case let data?: data as Data
            case nil: throw .init(subject: identifier, reason: .absent)
            }
        let key = CacheKey(data: data, keyboardType: keyboardType)
        let layout: Self =
            switch cache[key] {
            case let cached?: cached
            case nil:
                try DomainError<KeyLayoutReason>.catching(subject: identifier, as: { (error: DecodingError) in .corrupt(error as NSError) }) { () throws(DecodingError) in
                    try Self(data: data, keyboardType: keyboardType)
                }
            }
        cache[key] = layout
        return layout
    }

    package static func inputSourceChanges() -> AsyncStream<Void> { DistributedNotification.stream(names: [kTISNotifySelectedKeyboardInputSourceChanged as String]) }

    // --- [HOT_KEYS]

    @MainActor package static var reservedShortcuts: Set<SystemShortcut> {
        get throws(DomainError<KeyLayoutReason>) {
            let listed = try unsafe DomainError.checking(subject: "symbolic hot keys") { (listed: inout Unmanaged<CFArray>?) -> OSStatus in unsafe CopySymbolicHotKeys(&listed) }
            let entries = unsafe listed.takeRetainedValue() as [AnyObject]
            return try Set(
                entries.filter { (entry: AnyObject) -> Bool in (entry as? [String: Any])?[kHISymbolicHotKeyEnabled] as? Bool != false }.map {
                    (entry: AnyObject) throws(DomainError<KeyLayoutReason>) -> SystemShortcut in
                    let fields = entry as? [String: Any]
                    return switch (fields?[kHISymbolicHotKeyEnabled] as? Bool, fields?[kHISymbolicHotKeyCode] as? CGKeyCode, fields?[kHISymbolicHotKeyModifiers] as? Int) {
                    case (_?, let code?, let modifiers?): SystemShortcut(keyCode: code, modifierMask: ModifierMask(carbonModifiers: modifiers))
                    case (nil, _, _), (_, nil, _), (_, _, nil):
                        throw .init(
                            subject: "symbolic hot keys",
                            reason: .corrupt(DecodingError.typeMismatch([String: Any].self, DecodingError.Context(codingPath: [], debugDescription: String(describing: entry))) as NSError))
                    }
                })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RawSpan {
    fileprivate func element<Root, Value: ConvertibleFromBytes>(_ path: KeyPath<Root, Value>, of base: some BinaryInteger, at index: Int = 0) -> Value? {
        loadUnaligned(fromByteOffset: position(of: path, in: base, at: index), as: Value.self)
    }

    @discardableResult fileprivate func field<Root, Value: ConvertibleFromBytes>(
        _ path: KeyPath<Root, Value>, of base: some BinaryInteger, where valid: (Value) -> Bool = { _ in true }
    ) throws(DecodingError) -> Value {
        let offset = position(of: path, in: base)
        return switch loadUnaligned(fromByteOffset: offset, as: Value.self).flatMap({ (value: Value) in valid(value) ? value : nil }) {
        case let value?: value
        case nil: throw .dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "invalid \(path) at byte \(offset ?? Int(base))"))
        }
    }

    fileprivate func fits<Root, Value>(_ path: KeyPath<Root, Value>, of base: some BinaryInteger, length: Int) -> Bool {
        length == 0 || loadUnaligned(fromByteOffset: position(of: path, in: base).map { (start: Int) in start + length - 1 }, as: UInt8.self) != nil
    }

    fileprivate func subtable<Root>(_ format: KeyPath<Root, UInt16>, _ expected: Int, at offset: UInt32) -> Bool { offset > 0 && element(format, of: offset).map(Int.init) == expected }
}

extension TISInputSource {
    fileprivate subscript<Value: AnyObject>(property key: CFString) -> Value? {
        unsafe TISGetInputSourceProperty(self, key).map { (pointer: UnsafeMutableRawPointer) in unsafe Unmanaged<Value>.fromOpaque(pointer).takeUnretainedValue() }
    }
}

package func isSecureInputEnabled() -> Bool { IsSecureEventInputEnabled() }

private func position<Root, Value>(of path: KeyPath<Root, Value>, in base: some BinaryInteger, at index: Int = 0) -> Int? {
    MemoryLayout<Root>.offset(of: path).map { field in Int(base) + field + index * MemoryLayout<Value>.stride }
}
