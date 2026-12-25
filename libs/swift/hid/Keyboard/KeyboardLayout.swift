internal import Algorithms
internal import Carbon.HIToolbox
internal import Containers
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
public import Foundation
internal import Host
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct KeyboardLayout: Sendable {
    public struct DeadKey: Equatable, Sendable {
        fileprivate let map: CacheKey
        fileprivate let state: UInt32
    }

    public struct Translation: Equatable, Sendable {
        public let text: String
        public let deadKey: DeadKey?
    }

    private struct Candidate {
        enum Match {
            case character(Character)
            case continuation(UInt32)
        }

        let strokes: [Stroke]
        let match: Match
    }

    private struct ReverseIndex {
        let direct: [Character: Stroke]
        let composed: [Character: [Stroke]]
    }

    public struct InputSource: Equatable, Sendable {
        public let id: String
        public let modeID: String?
        public let localizedName: String?
        public let languages: [String]
    }

    public struct CacheConfiguration: Equatable, Sendable {
        public static let standard = Self()

        public let capacity: Int

        public init(capacity: Int = 16) { self.capacity = max(1, capacity) }
    }

    private enum Action {
        case down
        case legend
    }

    public enum Source: Sendable {
        case selected
        case asciiCapable
        case selectedOrASCII
    }

    fileprivate struct CacheKey: Hashable, Sendable {
        let data: Data
        let keyboardType: CGEventSourceKeyboardType
    }

    private static let maximumOutput = 255

    @MainActor private static var cache = BoundedCache<CacheKey, Self>(capacity: CacheConfiguration.standard.capacity)

    private let map: CacheKey
    private let keyCount: UInt16
    private let outputCapacity: Int
    private let modifierTables: [UInt8]
    private let defaultModifierTable: UInt16
    private let commandPositions: [CGKeyCode: CGKeyCode]
    private let legends: (standard: [CGKeyCode: String], command: [CGKeyCode: String])
    private let standard: ReverseIndex
    private let command: ReverseIndex
    public private(set) var selectedSource: InputSource?
    public private(set) var backingSource: InputSource?

    public init(data: Data, keyboardType: CGEventSourceKeyboardType) throws(DecodingError) {
        let bytes = data.bytes
        let headerStride = MemoryLayout<UCKeyboardTypeHeader>.stride
        let masks = (test: UInt16(kUCKeyOutputTestForIndexMask), state: UInt16(kUCKeyOutputStateIndexMask), index: UInt16(kUCKeyOutputGetIndexMask))
        try bytes.field(\UCKeyboardLayout.keyLayoutHeaderFormat, of: 0) { format in format == kUCKeyLayoutHeaderFormat }
        let featureOffset = try bytes.field(\UCKeyboardLayout.keyLayoutFeatureInfoOffset, of: 0) { offset in
            offset == 0
                || bytes.subtable(\UCKeyLayoutFeatureInfo.keyLayoutFeatureInfoFormat, kUCKeyLayoutFeatureInfoFormat, at: offset)
                    && bytes.element(\UCKeyLayoutFeatureInfo.maxOutputStringLength, of: offset).map { length in length <= Self.maximumOutput } == true
        }
        let count = try bytes.field(\UCKeyboardLayout.keyboardTypeCount, of: 0) { count in
            count > 0 && Int(count) <= bytes.byteCount / headerStride && bytes.fits(\UCKeyboardLayout.keyboardTypeList, of: 0, length: Int(count) * headerStride)
        }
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
                    bytes.fits(\UCKeyStateRecordsIndex.keyStateRecordOffsets, of: states, length: Int(count) * MemoryLayout<UInt32>.stride)
                        && (0..<Int(count)).compactMap { index in bytes.element(\UCKeyStateRecordsIndex.keyStateRecordOffsets, of: states, at: index) }.uniqued().allSatisfy { record in
                            let aligned = Int(record).isMultiple(of: MemoryLayout<UCKeyStateRecord>.alignment)
                            return switch (bytes.element(\UCKeyStateRecord.stateEntryCount, of: record).map(Int.init), bytes.element(\UCKeyStateRecord.stateEntryFormat, of: record).map(Int.init)) {
                            case (0?, .some): aligned
                            case (let entries?, kUCKeyStateEntryTerminalFormat?):
                                aligned && bytes.fits(\UCKeyStateRecord.stateEntryData, of: record, length: entries * MemoryLayout<UCKeyStateEntryTerminal>.stride)
                            case (let entries?, kUCKeyStateEntryRangeFormat?):
                                aligned && bytes.fits(\UCKeyStateRecord.stateEntryData, of: record, length: entries * MemoryLayout<UCKeyStateEntryRange>.stride)
                            case (.some, .some), (nil, _), (_, nil): false
                            }
                        }
                })
        let characters = try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyToCharTableIndexOffset, of: header) { offset in
            bytes.subtable(\UCKeyToCharTableIndex.keyToCharTableIndexFormat, kUCKeyToCharTableIndexFormat, at: offset)
        }
        let keyCount = try bytes.field(\UCKeyToCharTableIndex.keyToCharTableSize, of: characters) { size in size > 0 }
        let tableCount = try bytes.field(\UCKeyToCharTableIndex.keyToCharTableCount, of: characters) { count in
            count > 0 && Int(count) <= bytes.byteCount / MemoryLayout<UInt32>.stride
                && bytes.fits(\UCKeyToCharTableIndex.keyToCharTableOffsets, of: characters, length: Int(count) * MemoryLayout<UInt32>.stride)
                && (0..<Int(count)).compactMap { index in bytes.element(\UCKeyToCharTableIndex.keyToCharTableOffsets, of: characters, at: index) }.uniqued().allSatisfy { table in
                    Int(table).isMultiple(of: MemoryLayout<UCKeyOutput>.alignment)
                        && (0..<Int(keyCount)).allSatisfy { key in
                            bytes.loadUnaligned(fromByteOffset: Int(table) + key * MemoryLayout<UCKeyOutput>.stride, as: UCKeyOutput.self).map { output in
                                output & masks.test != masks.state || Int(output & masks.index) < records
                            } ?? false
                        }
                }
        }
        let modifiers = try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyModifiersToTableNumOffset, of: header) { offset in
            bytes.subtable(\UCKeyModifiersToTableNum.keyModifiersToTableNumFormat, kUCKeyModifiersToTableNumFormat, at: offset)
        }
        let defaultTable = try bytes.field(\UCKeyModifiersToTableNum.defaultTableNum, of: modifiers) { table in UInt32(table) < tableCount }
        let modifierCount = try bytes.field(\UCKeyModifiersToTableNum.modifiersCount, of: modifiers) { count in
            bytes.fits(\UCKeyModifiersToTableNum.tableNum, of: modifiers, length: Int(count))
                && (0..<Int(count)).allSatisfy { index in bytes.element(\UCKeyModifiersToTableNum.tableNum, of: modifiers, at: index).map { UInt32($0) < tableCount } ?? false }
        }
        try bytes.field(\UCKeyboardLayout.keyboardTypeList.keyStateTerminatorsOffset, of: header) { offset in
            offset == 0
                || bytes.subtable(\UCKeyStateTerminators.keyStateTerminatorsFormat, kUCKeyStateTerminatorsFormat, at: offset)
                    && bytes.element(\UCKeyStateTerminators.keyStateTerminatorCount, of: offset).map { count in
                        bytes.fits(\UCKeyStateTerminators.keyStateTerminators, of: offset, length: Int(count) * MemoryLayout<UCKeyCharSeq>.stride)
                    } ?? false
        }
        let sequenceOffset = try bytes.field(\UCKeyboardLayout.keyboardTypeList.keySequenceDataIndexOffset, of: header) { offset in
            offset == 0
                || bytes.subtable(\UCKeySequenceDataIndex.keySequenceDataIndexFormat, kUCKeySequenceDataIndexFormat, at: offset)
                    && bytes.element(\UCKeySequenceDataIndex.charSequenceCount, of: offset).map { (count: UInt16) -> Bool in
                        let bounds = (0...Int(count)).compactMap { index in bytes.element(\UCKeySequenceDataIndex.charSequenceOffsets, of: offset, at: index).map(Int.init) }
                        let alignment = MemoryLayout<UniChar>.alignment
                        return bounds.count == Int(count) + 1 && bounds.allSatisfy { boundary in boundary.isMultiple(of: alignment) }
                            && position(of: \UCKeySequenceDataIndex.charSequenceOffsets, in: 0, at: bounds.count).map { end in
                                ([end] + bounds + [bytes.byteCount - Int(offset)]).adjacentPairs().allSatisfy { lower, upper in lower <= upper }
                            } ?? false
                    } ?? false
        }
        let sequenceCount = sequenceOffset == 0 ? nil : bytes.element(\UCKeySequenceDataIndex.charSequenceCount, of: sequenceOffset).map(Int.init)
        let boundaries: [Int] =
            sequenceCount.map { count in (0...count).compactMap { index in bytes.element(\UCKeySequenceDataIndex.charSequenceOffsets, of: sequenceOffset, at: index).map(Int.init) } } ?? []
        let longestSequence = boundaries.adjacentPairs().map { lower, upper in (upper - lower) / MemoryLayout<UniChar>.stride }.max() ?? 0
        let reportedLength = featureOffset == 0 ? nil : bytes.element(\UCKeyLayoutFeatureInfo.maxOutputStringLength, of: featureOffset).map(Int.init)
        let capacity = min(Self.maximumOutput, max(reportedLength ?? 0, 2 * max(1, longestSequence)))
        let tables = (0..<Int(modifierCount)).compactMap { index in bytes.element(\UCKeyModifiersToTableNum.tableNum, of: modifiers, at: index) }
        let dataKey = CacheKey(data: data, keyboardType: keyboardType)
        let keys = 0..<keyCount
        let index = unsafe Self.withLayout(data) { layout in
            let command = Modifier.command.layoutState
            let legends: [[CGKeyCode: String]] = [UInt32.zero, command].map { modifiers in
                Dictionary(
                    uniqueKeysWithValues: keys.compactMap { code -> (CGKeyCode, String)? in
                        switch unsafe Self.read(layout, key: code, modifiers: modifiers, keyboardType: keyboardType, capacity: capacity, action: .legend) {
                        case .success(let result) where !result.text.isEmpty: (code, result.text)
                        case .success, .failure: nil
                        }
                    })
            }
            let (unmodified, commanded) = (legends[0], legends[1])
            let ordinary = Dictionary(grouping: unmodified, by: \.value)
            let positions = Dictionary(
                uniqueKeysWithValues: keys.compactMap { code -> (CGKeyCode, CGKeyCode)? in
                    let result = commanded[code]
                    return switch (result, result.flatMap { ordinary[$0] }) {
                    case (let hit?, let candidates?) where hit != unmodified[code] && candidates.count == 1: candidates.first.map { (code, $0.key) }
                    default: nil
                    }
                })
            let columns = [Modifier.shift, .option].combinations(ofCount: 0...).map { modifiers in
                (state: modifiers.reduce(0) { state, modifier in state | modifier.layoutState }, flags: CGEventFlags(modifiers.map(\.key.flag)))
            }
            let index = [0, command].map { layer in
                let inputs = product(columns, keys).map { column, code in
                    let (key, effective) = Self.translationInput(for: code, modifiers: layer | column.state, using: positions, tables: tables, fallback: defaultTable)
                    return (code: code, flags: column.flags, key: key, effective: effective)
                }
                let candidates: (UInt32?, [Stroke]) -> [Candidate] = { state, prefix in
                    inputs.compactMap { input -> Candidate? in
                        switch unsafe Self.read(layout, key: input.key, modifiers: input.effective, keyboardType: keyboardType, capacity: capacity, after: state) {
                        case .success(let result):
                            let hit: (Candidate.Match, Stroke.Text)? =
                                switch (result.text.first, result.state) {
                                case (nil, let continuation?): (.continuation(continuation), .deadKey)
                                case (let character?, nil) where result.text.dropFirst().isEmpty: (.character(character), .unicode(result.text))
                                default: nil
                                }
                            return hit.map { match, text in Candidate(strokes: prefix + [Stroke(code: input.code, flags: input.flags, text: text)], match: match) }
                        case .failure: return nil
                        }
                    }
                }
                let initial = candidates(nil, [])
                let states = sequence(first: (candidates: initial, seen: Set<UInt32>([]))) { level in
                    let pending = level.candidates.compactMap { hit -> (state: UInt32, strokes: [Stroke])? in
                        switch hit.match {
                        case .continuation(let state) where !level.seen.contains(state): (state, hit.strokes)
                        default: nil
                        }
                    }.uniqued(on: \.state)
                    let next = pending.flatMap { candidates($0.state, $0.strokes) }
                    return next.isEmpty ? nil : (next, level.seen.union(pending.map(\.state)))
                }
                func entries(_ hits: some Sequence<Candidate>) -> [(Character, [Stroke])] {
                    hits.compactMap { hit in
                        switch hit.match {
                        case .character(let character): (character, hit.strokes)
                        case .continuation: nil
                        }
                    }
                }
                let direct = Dictionary(entries(initial).compactMap { char, strokes in strokes.first.map { (char, $0) } }, uniquingKeysWith: { first, _ in first })
                let composed = Dictionary(entries(states.dropFirst().lazy.flatMap(\.candidates)).filter { direct[$0.0] == nil }, uniquingKeysWith: { first, _ in first })
                return ReverseIndex(direct: direct, composed: composed)
            }
            return (positions: positions, legends: (unmodified, commanded), standard: index[0], command: index[1])
        }
        (map, self.keyCount, outputCapacity, modifierTables, defaultModifierTable, commandPositions) = (dataKey, keyCount, capacity, tables, defaultTable, index.positions)
        (legends, standard, command) = (index.legends, index.standard, index.command)
    }

    public var keyboardType: CGEventSourceKeyboardType { map.keyboardType }

    @MainActor public static var reservedShortcuts: Set<SystemShortcut> {
        get throws(KeyboardError) {
            let listed = try unsafe KeyboardError.checking(as: KeyboardError.Reason.symbolicHotKeys) { (listed: inout Unmanaged<CFArray>?) -> OSStatus in unsafe CopySymbolicHotKeys(&listed) }
            let entries = unsafe listed.takeRetainedValue() as [AnyObject]
            return try Set(
                entries.filter { (entry: AnyObject) -> Bool in (entry as? [String: Any])?[kHISymbolicHotKeyEnabled] as? Bool != false }.map {
                    (entry: AnyObject) throws(KeyboardError) -> SystemShortcut in
                    let fields = entry as? [String: Any]
                    return switch (fields?[kHISymbolicHotKeyEnabled] as? Bool, fields?[kHISymbolicHotKeyCode] as? CGKeyCode, fields?[kHISymbolicHotKeyModifiers] as? Int) {
                    case (_?, let code?, let modifiers?): SystemShortcut(keyCode: code, modifierMask: ModifierMask(carbonModifiers: modifiers))
                    case (nil, _, _), (_, nil, _), (_, _, nil):
                        throw .init(.corruptSymbolicHotKeys(DecodingError.typeMismatch([String: Any].self, DecodingError.Context(codingPath: [], debugDescription: String(describing: entry)))))
                    }
                })
        }
    }

    // --- [TRANSLATION]

    public func matches(_ other: Self) -> Bool { map == other.map }

    public func strokes(typing character: Character, holding modifiers: Set<Modifier> = []) -> [Stroke]? {
        let index = modifiers.contains(.command) ? command : standard
        let mapped = Self.characters(for: character, holding: modifiers).firstNonNil { candidate in index.direct[candidate].map { [$0] } ?? index.composed[candidate] }
        return switch (modifiers.isEmpty, mapped) {
        case (false, let mapped?):
            switch Result(catching: { () throws(KeyboardError) in try resolved(mapped, holding: modifiers) }) {
            case .success(let resolved): resolved
            case .failure: nil
            }
        default: mapped
        }
    }

    private func resolved(_ strokes: [Stroke], holding modifiers: Set<Modifier>) throws(KeyboardError) -> [Stroke] {
        let held = CGEventFlags(modifiers.map(\.key.flag))
        let initial = Result<(deadKey: DeadKey?, output: [Stroke]), KeyboardError>.success((nil, []))
        return try strokes.reduce(initial) { pending, stroke in
            pending.flatMap { state in
                Result { () throws(KeyboardError) in
                    let flags = stroke.flags.union(held)
                    let translation = try translate(stroke.code, modifiers: ModifierMask(flags: flags), after: state.deadKey)
                    let text: Stroke.Text? = translation.flatMap { result in result.text.isEmpty ? (result.deadKey == nil ? nil : .deadKey) : .unicode(result.text) }
                    return (translation?.deadKey, state.output + [Stroke(code: stroke.code, flags: flags, text: text)])
                }
            }
        }.get().output
    }

    package func stroke(forShortcut character: Character, holding modifiers: Set<Modifier>) -> Stroke? {
        let direct = (modifiers.contains(.command) ? command : standard).direct
        return Self.characters(for: character, holding: modifiers).firstNonNil { direct[$0] }
    }

    private static func characters(for character: Character, holding modifiers: Set<Modifier>) -> [Character] {
        modifiers.isDisjoint(with: [.command, .control]) ? [character] : Array(character.lowercased()) + [character]
    }

    public func legend(for keyCode: CGKeyCode, modifiers: ModifierMask = []) -> String? {
        switch modifiers.layoutState {
        case 0: legends.standard[keyCode]
        case Modifier.command.layoutState: legends.command[keyCode]
        case let modifiers:
            {
                let (key, state) = Self.translationInput(for: keyCode, modifiers: modifiers, using: commandPositions, tables: modifierTables, fallback: defaultModifierTable)
                return key < keyCount
                    ? unsafe Self.withLayout(map.data) { layout -> String? in
                        switch unsafe Self.read(layout, key: key, modifiers: state, keyboardType: keyboardType, capacity: outputCapacity, action: .legend) {
                        case .success(let result) where !result.text.isEmpty: result.text
                        case .success, .failure: nil
                        }
                    } : nil
            }()
        }
    }

    public func translate(_ keyCode: CGKeyCode, modifiers: ModifierMask = [], after deadKey: DeadKey? = nil) throws(KeyboardError) -> Translation? {
        let (key, state) = Self.translationInput(for: keyCode, modifiers: modifiers.layoutState, using: commandPositions, tables: modifierTables, fallback: defaultModifierTable)
        return switch (key < keyCount, deadKey == nil || deadKey?.map == map) {
        case (_, false): throw .init(.mismatchedDeadKey)
        case (false, true): nil
        case (true, true):
            try unsafe Self.withLayout(map.data) { layout in unsafe Self.read(layout, key: key, modifiers: state, keyboardType: keyboardType, capacity: outputCapacity, after: deadKey?.state) }.map {
                result in Translation(text: result.text, deadKey: result.state.map { state in DeadKey(map: map, state: state) })
            }.get()
        }
    }

    private static func translationInput(for key: CGKeyCode, modifiers: UInt32, using positions: [CGKeyCode: CGKeyCode], tables: [UInt8], fallback: UInt16) -> (CGKeyCode, UInt32) {
        let command = Modifier.command.layoutState
        func table(_ state: UInt32) -> UInt16 { tables.indices.contains(Int(state)) ? UInt16(tables[Int(state)]) : fallback }
        let remaining = modifiers & ~command
        let shiftAndOption = Modifier.shift.layoutState | Modifier.option.layoutState
        return modifiers & command != 0 && remaining != 0 && remaining & ~shiftAndOption == 0 && table(modifiers) == table(command)
            ? positions[key].map { ($0, remaining) } ?? (key, modifiers) : (key, modifiers)
    }

    private static func withLayout<Value>(_ data: Data, _ body: (UnsafePointer<UCKeyboardLayout>?) -> Value) -> Value {
        unsafe data.withUnsafeBytes { source in
            withUnsafeTemporaryAllocation(byteCount: source.count, alignment: MemoryLayout<UCKeyboardLayout>.alignment) { (storage: UnsafeMutableRawBufferPointer) in
                unsafe storage.copyMemory(from: source)
                return unsafe body(storage.baseAddress?.bindMemory(to: UCKeyboardLayout.self, capacity: 1))
            }
        }
    }

    private static func read(
        _ layout: UnsafePointer<UCKeyboardLayout>?, key: CGKeyCode, modifiers: UInt32, keyboardType: CGEventSourceKeyboardType, capacity: Int, after previous: UInt32? = nil, action: Action = .down
    ) -> Result<(text: String, state: UInt32?), KeyboardError> {
        withUnsafeTemporaryAllocation(of: UniChar.self, capacity: capacity) { units in
            var next = previous ?? 0
            var length = 0
            let (nativeAction, options) = action == .legend ? (kUCKeyActionDisplay, kUCKeyTranslateNoDeadKeysMask) : (kUCKeyActionDown, 0)
            let status = unsafe UCKeyTranslate(layout, key, UInt16(nativeAction), modifiers, keyboardType, OptionBits(options), &next, units.count, &length, units.baseAddress)
            let stateID = UInt16(truncatingIfNeeded: next)
            return switch status {
            case noErr where (0...units.count).contains(length): .success((unsafe String(decoding: units.prefix(length), as: UTF16.self), stateID == 0 ? nil : next))
            case noErr: .failure(.init(.translation(key, OSStatus(paramErr))))
            default: .failure(.init(.translation(key, status)))
            }
        }
    }

    // --- [INPUT_SOURCES]

    @MainActor public static func configureCache(_ configuration: CacheConfiguration) { cache = BoundedCache<CacheKey, Self>(capacity: configuration.capacity) }

    @MainActor public static func current(for event: CGEvent, from source: Source = .selected) throws(KeyboardError) -> Self {
        let keyboardType = CGEventSourceKeyboardType(exactly: event.getIntegerValueField(.keyboardEventKeyboardType))
        return try current(keyboardType: keyboardType, from: source)
    }

    @MainActor public static func current(keyboardType: CGEventSourceKeyboardType? = nil, from source: Source = .selected) throws(KeyboardError) -> Self {
        let keyboardType = keyboardType ?? CGEventSourceKeyboardType(LMGetKbdType())
        let selectedLayout: () -> TISInputSource? = { unsafe TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() }
        let ascii: () -> TISInputSource? = { unsafe TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() }
        let inputs =
            switch source {
            case .selected: [selectedLayout]
            case .asciiCapable: [ascii]
            case .selectedOrASCII: [selectedLayout, ascii]
            }
        let candidate: (input: TISInputSource, data: Data)? = inputs.firstNonNil { copy in
            copy().flatMap { input in (input[property: kTISPropertyUnicodeKeyLayoutData] as CFData?).map { data in (input, data as Data) } }
        }
        let (input, data) =
            switch candidate {
            case let candidate?: candidate
            case nil: throw KeyboardError(.noInputSource)
            }
        let selected = unsafe TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        let identity = input.identity
        let key = CacheKey(data: data, keyboardType: keyboardType)
        var layout: Self =
            switch cache[key] {
            case let cached?: cached
            case nil:
                try KeyboardError.catching(as: { (error: DecodingError) in .corruptLayout(identity?.id, error) }, { () throws(DecodingError) in try Self(data: data, keyboardType: keyboardType) })
            }
        cache[key] = layout
        layout.selectedSource = selected?.identity
        layout.backingSource = identity
        return layout
    }

    @MainActor public static func inputSourceChanges(keyboardType: CGEventSourceKeyboardType? = nil, from source: Source = .selected) -> AsyncStream<Result<Self, KeyboardError>> {
        let names = [kTISNotifySelectedKeyboardInputSourceChanged as String, kTISNotifyEnabledKeyboardInputSourcesChanged as String]
        let notifications = DistributedNotificationCenter.notifications(named: Set(names.map(Notification.Name.init(_:)))) { _ in () }
        let (updates, continuation) = AsyncStream.makeStream(of: Result<Self, KeyboardError>.self, bufferingPolicy: .bufferingNewest(1))
        let read: @MainActor @Sendable () -> Result<Self, KeyboardError> = { Result { () throws(KeyboardError) in try current(keyboardType: keyboardType, from: source) } }
        let initial = read()
        continuation.yield(initial)
        let reader = Task { @MainActor in
            _ = await notifications.reduce(into: initial) { @Sendable previous, _ in
                let next = await read()
                let update: Result<Self, KeyboardError>? =
                    switch (previous, next) {
                    case (.success(let old), .success(let new)) where old.map == new.map && old.selectedSource == new.selectedSource && old.backingSource == new.backingSource: nil
                    case (.failure(let old), .failure(let new)) where old.reason.wireCase == new.reason.wireCase: nil
                    default: next
                    }
                previous = next
                switch update {
                case let changed?: continuation.yield(changed)
                case nil: ()
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in reader.cancel() }
        return updates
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

    fileprivate func subtable<Root>(_ format: KeyPath<Root, UInt16>, _ expected: Int, at offset: UInt32) -> Bool {
        offset > 0 && Int(offset).isMultiple(of: MemoryLayout<Root>.alignment) && element(format, of: offset).map(Int.init) == expected
    }
}

private func position<Root, Value>(of path: KeyPath<Root, Value>, in base: some BinaryInteger, at index: Int = 0) -> Int? {
    MemoryLayout<Root>.offset(of: path).map { field in Int(base) + field + index * MemoryLayout<Value>.stride }
}

extension TISInputSource {
    fileprivate var identity: KeyboardLayout.InputSource? {
        let id = self[property: kTISPropertyInputSourceID] as CFString?
        let mode = self[property: kTISPropertyInputModeID] as CFString?
        let name = self[property: kTISPropertyLocalizedName] as CFString?
        let languages = (self[property: kTISPropertyInputSourceLanguages] as CFArray?) as? [String] ?? []
        return id.map { id in KeyboardLayout.InputSource(id: id as String, modeID: mode.map { $0 as String }, localizedName: name.map { $0 as String }, languages: languages) }
    }

    fileprivate subscript<Value: AnyObject>(property key: CFString) -> Value? {
        unsafe TISGetInputSourceProperty(self, key).map { (pointer: UnsafeMutableRawPointer) in unsafe Unmanaged<Value>.fromOpaque(pointer).takeUnretainedValue() }
    }
}

private let secureInputLock = Mutex(())

package func isSecureInputEnabled() -> Bool { secureInputLock.withLock { _ in IsSecureEventInputEnabled() } }
