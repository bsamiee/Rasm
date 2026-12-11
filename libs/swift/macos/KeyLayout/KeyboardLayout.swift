internal import Carbon.HIToolbox
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
public import Errors
public import Foundation
internal import Host
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class KeyboardLayout: Sendable {
    // --- [TYPES]

    private struct CacheKey: Hashable, Sendable {
        let keyboardType: CGEventSourceKeyboardType
        let data: Data
    }

    private struct LayoutCache: ~Copyable {
        let limit: Int
        private var order: [CacheKey] = []
        private var entries: [CacheKey: KeyboardLayout] = [:]

        init(limit: Int) {
            self.limit = limit
        }

        mutating func read(_ key: CacheKey) -> KeyboardLayout? {
            guard let hit = entries[key] else { return nil }
            if let index = order.firstIndex(of: key) {
                order.remove(at: index)
                order.append(key)
            }
            return hit
        }

        mutating func store(_ layout: KeyboardLayout, for key: CacheKey) {
            if let index = order.firstIndex(of: key) {
                order.remove(at: index)
            } else if order.count >= limit {
                entries.removeValue(forKey: order.removeFirst())
            }
            order.append(key)
            entries[key] = layout
        }
    }

    // --- [CONSTANTS]

    private static let cacheLimit = 16
    private static let combinations: [(state: UInt32, flags: CGEventFlags)] = [
        (0, []),
        (Modifier.shift.layoutState, Modifier.shift.key.flag),
        (Modifier.option.layoutState, Modifier.option.key.flag),
        (Modifier.shift.layoutState | Modifier.option.layoutState, Modifier.shift.key.flag.union(Modifier.option.key.flag)),
    ]
    private static let cache = Mutex(LayoutCache(limit: cacheLimit))

    // --- [STATE]

    private let data: Data
    private let keyboardType: CGEventSourceKeyboardType
    private let keyCodes: Range<CGKeyCode>
    private let tables = Mutex<[UInt32: [Character: [Stroke]]]>([:])

    public init?(data: Data, keyboardType: CGEventSourceKeyboardType) {
        let bytes = data.bytes
        guard let keyCount = Self.validatedKeyCount(in: bytes, keyboardType: keyboardType) else { return nil }
        self.data = data
        self.keyboardType = keyboardType
        keyCodes = 0..<keyCount
    }

    // --- [VALIDATION]

    private static func validatedKeyCount(in bytes: RawSpan, keyboardType: CGEventSourceKeyboardType) -> UInt16? {
        guard let headerFormatOffset = MemoryLayout<UCKeyboardLayout>.offset(of: \.keyLayoutHeaderFormat),
            let featureInfoOffsetField = MemoryLayout<UCKeyboardLayout>.offset(of: \.keyLayoutFeatureInfoOffset),
            let countOffset = MemoryLayout<UCKeyboardLayout>.offset(of: \.keyboardTypeCount),
            let listOffset = MemoryLayout<UCKeyboardLayout>.offset(of: \.keyboardTypeList),
            bytes.loadUnaligned(fromByteOffset: headerFormatOffset, as: UInt16.self) == UInt16(kUCKeyLayoutHeaderFormat),
            let featureInfoOffset = bytes.loadUnaligned(fromByteOffset: featureInfoOffsetField, as: UInt32.self),
            let count = bytes.loadUnaligned(fromByteOffset: countOffset, as: UInt32.self),
            count > 0,
            bytes.byteCount >= listOffset
        else { return nil }

        if featureInfoOffset != 0 {
            guard let formatOffset = MemoryLayout<UCKeyLayoutFeatureInfo>.offset(of: \.keyLayoutFeatureInfoFormat),
                let maxLengthOffset = MemoryLayout<UCKeyLayoutFeatureInfo>.offset(of: \.maxOutputStringLength),
                bytes.loadUnaligned(fromByteOffset: Int(featureInfoOffset) + formatOffset, as: UInt16.self) == UInt16(kUCKeyLayoutFeatureInfoFormat),
                bytes.loadUnaligned(fromByteOffset: Int(featureInfoOffset) + maxLengthOffset, as: UInt32.self) != nil
            else { return nil }
        }

        let headerStride = MemoryLayout<UCKeyboardTypeHeader>.stride
        guard Int(count) <= (bytes.byteCount - listOffset) / headerStride,
            let firstOffset = MemoryLayout<UCKeyboardTypeHeader>.offset(of: \.keyboardTypeFirst),
            let lastOffset = MemoryLayout<UCKeyboardTypeHeader>.offset(of: \.keyboardTypeLast),
            let modOffsetField = MemoryLayout<UCKeyboardTypeHeader>.offset(of: \.keyModifiersToTableNumOffset),
            let charOffsetField = MemoryLayout<UCKeyboardTypeHeader>.offset(of: \.keyToCharTableIndexOffset),
            let stateOffsetField = MemoryLayout<UCKeyboardTypeHeader>.offset(of: \.keyStateRecordsIndexOffset),
            let termOffsetField = MemoryLayout<UCKeyboardTypeHeader>.offset(of: \.keyStateTerminatorsOffset),
            let seqOffsetField = MemoryLayout<UCKeyboardTypeHeader>.offset(of: \.keySequenceDataIndexOffset)
        else { return nil }

        let headers: [(first: UInt32, last: UInt32, base: Int)] = (0..<Int(count)).compactMap { index in
            let base = listOffset + index * headerStride
            guard let first = bytes.loadUnaligned(fromByteOffset: base + firstOffset, as: UInt32.self),
                let last = bytes.loadUnaligned(fromByteOffset: base + lastOffset, as: UInt32.self)
            else { return nil }
            return (first, last, base)
        }
        guard headers.count == Int(count),
            let selected = headers.first(where: { header in header.first <= keyboardType && keyboardType <= header.last }) ?? headers.first,
            let modOffset = bytes.loadUnaligned(fromByteOffset: selected.base + modOffsetField, as: UInt32.self),
            let charIndexOffset = bytes.loadUnaligned(fromByteOffset: selected.base + charOffsetField, as: UInt32.self),
            let stateIndexOffset = bytes.loadUnaligned(fromByteOffset: selected.base + stateOffsetField, as: UInt32.self),
            let terminatorsOffset = bytes.loadUnaligned(fromByteOffset: selected.base + termOffsetField, as: UInt32.self),
            let sequenceOffset = bytes.loadUnaligned(fromByteOffset: selected.base + seqOffsetField, as: UInt32.self),
            modOffset > 0,
            charIndexOffset > 0
        else { return nil }

        guard let (keyCount, tableCount, tableOffsets) = validatedCharTables(in: bytes, at: Int(charIndexOffset)),
            validatedModifiers(in: bytes, at: Int(modOffset), tableCount: tableCount),
            let stateRecordCount = validatedStateRecords(in: bytes, at: Int(stateIndexOffset)),
            validatedTerminators(in: bytes, at: Int(terminatorsOffset)),
            validatedSequences(in: bytes, at: Int(sequenceOffset)),
            validatedCharTableReferences(in: bytes, tableOffsets: tableOffsets, keyCount: Int(keyCount), stateRecordCount: stateRecordCount)
        else { return nil }
        return keyCount
    }

    private static func validatedModifiers(in bytes: RawSpan, at offset: Int, tableCount: UInt32) -> Bool {
        guard let formatOffset = MemoryLayout<UCKeyModifiersToTableNum>.offset(of: \.keyModifiersToTableNumFormat),
            let defaultOffset = MemoryLayout<UCKeyModifiersToTableNum>.offset(of: \.defaultTableNum),
            let countOffset = MemoryLayout<UCKeyModifiersToTableNum>.offset(of: \.modifiersCount),
            let tableNumOffset = MemoryLayout<UCKeyModifiersToTableNum>.offset(of: \.tableNum),
            bytes.loadUnaligned(fromByteOffset: offset + formatOffset, as: UInt16.self) == UInt16(kUCKeyModifiersToTableNumFormat),
            let defaultTable = bytes.loadUnaligned(fromByteOffset: offset + defaultOffset, as: UInt16.self),
            UInt32(defaultTable) < tableCount,
            let modifiersCount = bytes.loadUnaligned(fromByteOffset: offset + countOffset, as: UInt32.self),
            offset + tableNumOffset <= bytes.byteCount,
            Int(modifiersCount) <= bytes.byteCount - (offset + tableNumOffset)
        else { return false }
        let arrayStart = offset + tableNumOffset
        return (0..<Int(modifiersCount)).allSatisfy { index in
            guard let mapped = bytes.loadUnaligned(fromByteOffset: arrayStart + index, as: UInt8.self) else { return false }
            return UInt32(mapped) < tableCount
        }
    }

    private static func validatedCharTables(in bytes: RawSpan, at offset: Int) -> (keyCount: UInt16, tableCount: UInt32, tableOffsets: [Int])? {
        guard let formatOffset = MemoryLayout<UCKeyToCharTableIndex>.offset(of: \.keyToCharTableIndexFormat),
            let sizeOffset = MemoryLayout<UCKeyToCharTableIndex>.offset(of: \.keyToCharTableSize),
            let countOffset = MemoryLayout<UCKeyToCharTableIndex>.offset(of: \.keyToCharTableCount),
            let offsetsField = MemoryLayout<UCKeyToCharTableIndex>.offset(of: \.keyToCharTableOffsets),
            bytes.loadUnaligned(fromByteOffset: offset + formatOffset, as: UInt16.self) == UInt16(kUCKeyToCharTableIndexFormat),
            let keyCount = bytes.loadUnaligned(fromByteOffset: offset + sizeOffset, as: UInt16.self),
            keyCount > 0,
            let tableCount = bytes.loadUnaligned(fromByteOffset: offset + countOffset, as: UInt32.self),
            tableCount > 0,
            offset + offsetsField <= bytes.byteCount,
            Int(tableCount) <= (bytes.byteCount - (offset + offsetsField)) / MemoryLayout<UInt32>.stride
        else { return nil }
        let tableByteSize = Int(keyCount) * MemoryLayout<UCKeyOutput>.stride
        let tableOffsets: [Int] = (0..<Int(tableCount)).compactMap { index in
            guard let rawOffset = bytes.loadUnaligned(fromByteOffset: offset + offsetsField + index * MemoryLayout<UInt32>.stride, as: UInt32.self) else { return nil }
            let tableOffset = Int(rawOffset)
            guard tableOffset <= bytes.byteCount, tableByteSize <= bytes.byteCount - tableOffset else { return nil }
            return tableOffset
        }
        guard tableOffsets.count == Int(tableCount) else { return nil }
        return (keyCount, tableCount, tableOffsets)
    }

    private static func validatedStateRecords(in bytes: RawSpan, at offset: Int) -> Int? {
        guard offset != 0 else { return 0 }
        guard let formatOffset = MemoryLayout<UCKeyStateRecordsIndex>.offset(of: \.keyStateRecordsIndexFormat),
            let countOffset = MemoryLayout<UCKeyStateRecordsIndex>.offset(of: \.keyStateRecordCount),
            let offsetsField = MemoryLayout<UCKeyStateRecordsIndex>.offset(of: \.keyStateRecordOffsets),
            bytes.loadUnaligned(fromByteOffset: offset + formatOffset, as: UInt16.self) == UInt16(kUCKeyStateRecordsIndexFormat),
            let recordCount = bytes.loadUnaligned(fromByteOffset: offset + countOffset, as: UInt16.self),
            offset + offsetsField <= bytes.byteCount,
            Int(recordCount) <= (bytes.byteCount - (offset + offsetsField)) / MemoryLayout<UInt32>.stride,
            let entryCountOffset = MemoryLayout<UCKeyStateRecord>.offset(of: \.stateEntryCount),
            let entryFormatOffset = MemoryLayout<UCKeyStateRecord>.offset(of: \.stateEntryFormat),
            let entryDataOffset = MemoryLayout<UCKeyStateRecord>.offset(of: \.stateEntryData)
        else { return nil }
        let allValid = (0..<Int(recordCount)).allSatisfy { index in
            guard let rawRecordOffset = bytes.loadUnaligned(fromByteOffset: offset + offsetsField + index * MemoryLayout<UInt32>.stride, as: UInt32.self) else { return false }
            let recordOffset = Int(rawRecordOffset)
            guard let entryCount = bytes.loadUnaligned(fromByteOffset: recordOffset + entryCountOffset, as: UInt16.self),
                let entryFormat = bytes.loadUnaligned(fromByteOffset: recordOffset + entryFormatOffset, as: UInt16.self),
                recordOffset + entryDataOffset <= bytes.byteCount
            else { return false }
            guard entryCount > 0 else { return true }
            let entryStride: Int? =
                switch Int(entryFormat) {
                    case kUCKeyStateEntryTerminalFormat: MemoryLayout<UCKeyStateEntryTerminal>.stride
                    case kUCKeyStateEntryRangeFormat: MemoryLayout<UCKeyStateEntryRange>.stride
                    default: nil
                }
            guard let entryStride else { return false }
            return Int(entryCount) * entryStride <= bytes.byteCount - (recordOffset + entryDataOffset)
        }
        return allValid ? Int(recordCount) : nil
    }

    private static func validatedTerminators(in bytes: RawSpan, at offset: Int) -> Bool {
        guard offset != 0 else { return true }
        guard let formatOffset = MemoryLayout<UCKeyStateTerminators>.offset(of: \.keyStateTerminatorsFormat),
            let countOffset = MemoryLayout<UCKeyStateTerminators>.offset(of: \.keyStateTerminatorCount),
            let arrayOffset = MemoryLayout<UCKeyStateTerminators>.offset(of: \.keyStateTerminators),
            bytes.loadUnaligned(fromByteOffset: offset + formatOffset, as: UInt16.self) == UInt16(kUCKeyStateTerminatorsFormat),
            let count = bytes.loadUnaligned(fromByteOffset: offset + countOffset, as: UInt16.self),
            offset + arrayOffset <= bytes.byteCount
        else { return false }
        return Int(count) * MemoryLayout<UCKeyCharSeq>.stride <= bytes.byteCount - (offset + arrayOffset)
    }

    private static func validatedSequences(in bytes: RawSpan, at offset: Int) -> Bool {
        guard offset != 0 else { return true }
        guard let formatOffset = MemoryLayout<UCKeySequenceDataIndex>.offset(of: \.keySequenceDataIndexFormat),
            let countOffset = MemoryLayout<UCKeySequenceDataIndex>.offset(of: \.charSequenceCount),
            let offsetsField = MemoryLayout<UCKeySequenceDataIndex>.offset(of: \.charSequenceOffsets),
            bytes.loadUnaligned(fromByteOffset: offset + formatOffset, as: UInt16.self) == UInt16(kUCKeySequenceDataIndexFormat),
            let count = bytes.loadUnaligned(fromByteOffset: offset + countOffset, as: UInt16.self),
            offset + offsetsField <= bytes.byteCount,
            (Int(count) + 1) * MemoryLayout<UInt16>.stride <= bytes.byteCount - (offset + offsetsField)
        else { return false }
        let headerEnd = offsetsField + (Int(count) + 1) * MemoryLayout<UInt16>.stride
        let offsets: [Int] = (0...Int(count)).compactMap { index in
            bytes.loadUnaligned(fromByteOffset: offset + offsetsField + index * MemoryLayout<UInt16>.stride, as: UInt16.self).map(Int.init)
        }
        guard offsets.count == Int(count) + 1,
            let first = offsets.first,
            let last = offsets.last,
            first >= headerEnd,
            last <= bytes.byteCount - offset
        else { return false }
        return zip(offsets, offsets.dropFirst()).allSatisfy { current, next in current <= next }
    }

    private static func validatedCharTableReferences(in bytes: RawSpan, tableOffsets: [Int], keyCount: Int, stateRecordCount: Int) -> Bool {
        let testMask = UInt16(kUCKeyOutputTestForIndexMask)
        let stateMask = UInt16(kUCKeyOutputStateIndexMask)
        let indexMask = UInt16(kUCKeyOutputGetIndexMask)
        let stride = MemoryLayout<UCKeyOutput>.stride
        return tableOffsets.allSatisfy { tableOffset in
            (0..<keyCount).allSatisfy { keyIndex in
                guard let entry = bytes.loadUnaligned(fromByteOffset: tableOffset + keyIndex * stride, as: UCKeyOutput.self) else { return false }
                guard (entry & testMask) == stateMask else { return true }
                return Int(entry & indexMask) < stateRecordCount
            }
        }
    }

    // --- [LAYOUT]

    @MainActor
    public static func current(keyboardType: CGEventSourceKeyboardType) throws(DomainError<KeyLayoutReason>) -> KeyboardLayout {
        try loadInputSource(keyboardType: keyboardType) {
            unsafe TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        }
    }

    @MainActor
    public static func asciiCapable(keyboardType: CGEventSourceKeyboardType) throws(DomainError<KeyLayoutReason>) -> KeyboardLayout {
        try loadInputSource(keyboardType: keyboardType) {
            unsafe TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        }
    }

    @MainActor
    private static func loadInputSource(keyboardType: CGEventSourceKeyboardType, copySource: () -> TISInputSource?) throws(DomainError<KeyLayoutReason>) -> KeyboardLayout {
        guard let source = copySource() else {
            throw DomainError<KeyLayoutReason>(subject: "keyboard layout input source", reason: .absent)
        }
        let identifier: String =
            unsafe TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map { (property: UnsafeMutableRawPointer) -> String in
                unsafe Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue() as String
            } ?? String(describing: source)
        guard let property = unsafe TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            throw DomainError<KeyLayoutReason>(subject: identifier, reason: .absent)
        }
        let rawData: Data = unsafe Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        let key = CacheKey(keyboardType: keyboardType, data: rawData)
        if let cached = cache.withLock({ cached in cached.read(key) }) { return cached }
        guard let layout = KeyboardLayout(data: rawData, keyboardType: keyboardType) else {
            throw DomainError<KeyLayoutReason>(
                subject: identifier,
                reason: .corrupt(DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: kTISPropertyUnicodeKeyLayoutData as String)) as NSError),
            )
        }
        cache.withLock { cached in cached.store(layout, for: key) }
        return layout
    }

    public static func inputSourceChanges() -> AsyncStream<Void> {
        DistributedNotification.stream(names: [kTISNotifySelectedKeyboardInputSourceChanged as String])
    }

    public func strokes(typing character: Character, holding modifiers: Set<Modifier>) -> [Stroke]? {
        let lowered: String = character.lowercased()
        let candidates: [Character] = !modifiers.isDisjoint(with: [.command, .control]) && lowered != String(character) ? Array(lowered) + [character] : [character]
        let heldStates: [UInt32] = modifiers.contains(.command) ? [Modifier.command.layoutState, 0] : [0]
        return candidates.lazy.compactMap { candidate in
            heldStates.lazy.compactMap { state in self.table(holding: state)[candidate] }.first
        }.first
    }

    private func table(holding held: UInt32) -> [Character: [Stroke]] {
        if let cached = tables.withLock({ map in map[held] }) { return cached }
        let built = buildTable(holding: held)
        tables.withLock { map in map[held] = built }
        return built
    }

    private enum TranslationOutcome {
        case character(Character)
        case deadKey(UInt32)
        case ignored
    }

    private func buildTable(holding held: UInt32) -> [Character: [Stroke]] {
        let inputs: [(code: CGKeyCode, modifierState: UInt32, flags: CGEventFlags)] = Self.combinations.flatMap { combo in
            keyCodes.map { code in (code: code, modifierState: held | combo.state, flags: combo.flags) }
        }
        return unsafe data.withUnsafeBytes { (layout: UnsafeRawBufferPointer) -> [Character: [Stroke]] in
            guard let pointer = unsafe layout.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return [:] }
            return withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { (units: UnsafeMutableBufferPointer<UniChar>) -> [Character: [Stroke]] in
                func translate(_ input: (code: CGKeyCode, modifierState: UInt32, flags: CGEventFlags), deadState: UInt32) -> TranslationOutcome {
                    var next = deadState
                    var length = 0
                    let status: OSStatus = unsafe UCKeyTranslate(
                        pointer,
                        input.code,
                        UInt16(kUCKeyActionDown),
                        input.modifierState,
                        keyboardType,
                        0,
                        &next,
                        units.count,
                        &length,
                        units.baseAddress,
                    )
                    guard status == noErr else { return .ignored }
                    let text: String? = length > 0 ? unsafe String(decoding: units.prefix(length), as: UTF16.self) : nil
                    return switch (text, next != 0) {
                        case (let value?, _) where value.count == 1: value.first.map(TranslationOutcome.character) ?? .ignored
                        case (nil, true): .deadKey(next)
                        default: .ignored
                    }
                }

                let firstPass = inputs.map { input in (input: input, outcome: translate(input, deadState: 0)) }
                let direct: [Character: [Stroke]] = Dictionary(
                    firstPass.compactMap { entry -> (Character, [Stroke])? in
                        switch entry.outcome {
                            case .character(let character):
                                (character, [Stroke(code: entry.input.code, flags: entry.input.flags, text: .unicode(String(character)))])
                            case .deadKey, .ignored:
                                nil
                        }
                    },
                    uniquingKeysWith: { first, _ in first },
                )
                let deadKeys: [(state: UInt32, stroke: Stroke)] = firstPass.reduce(
                    into: (seen: Set<UInt32>(), entries: [(state: UInt32, stroke: Stroke)]())
                ) { state, entry in
                    if case .deadKey(let deadState) = entry.outcome, state.seen.insert(deadState).inserted {
                        state.entries.append((deadState, Stroke(code: entry.input.code, flags: entry.input.flags, text: .deadKey)))
                    }
                }.entries
                let composed: [Character: [Stroke]] = Dictionary(
                    deadKeys.flatMap { dead in
                        inputs.compactMap { input -> (Character, [Stroke])? in
                            switch translate(input, deadState: dead.state) {
                                case .character(let character):
                                    (character, [dead.stroke, Stroke(code: input.code, flags: input.flags, text: .unicode(String(character)))])
                                case .deadKey, .ignored:
                                    nil
                            }
                        }
                    },
                    uniquingKeysWith: { first, _ in first },
                )
                return direct.merging(composed) { first, _ in first }
            }
        }
    }

    // --- [HOT_KEYS]

    @MainActor
    public static var reservedShortcuts: Set<SystemShortcut> {
        get throws(DomainError<KeyLayoutReason>) {
            var listed: Unmanaged<CFArray>?
            let status: OSStatus = unsafe CopySymbolicHotKeys(&listed)
            let entries: [AnyObject]? = unsafe listed?.takeRetainedValue() as? [AnyObject]
            guard status == noErr, let entries else {
                throw DomainError<KeyLayoutReason>(subject: "symbolic hot keys", osStatus: status)
            }
            let shortcuts: [SystemShortcut?] = try entries.map { (entry: AnyObject) throws(DomainError<KeyLayoutReason>) -> SystemShortcut? in
                let fields = entry as? [String: Any]
                return switch (fields?[kHISymbolicHotKeyEnabled] as? Bool, fields?[kHISymbolicHotKeyCode] as? CGKeyCode, fields?[kHISymbolicHotKeyModifiers] as? Int) {
                    case (false?, _, _): nil
                    case (true?, let code?, let modifiers?): SystemShortcut(keyCode: code, carbonModifiers: modifiers)
                    default:
                        throw DomainError<KeyLayoutReason>(
                            subject: "symbolic hot keys",
                            reason: .corrupt(DecodingError.typeMismatch([String: Any].self, DecodingError.Context(codingPath: [], debugDescription: String(describing: entry))) as NSError),
                        )
                }
            }
            return Set(shortcuts.compactMap(\.self))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public func isSecureInputEnabled() -> Bool {
    IsSecureEventInputEnabled()
}
