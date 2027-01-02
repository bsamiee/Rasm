internal import Algorithms
internal import Carbon.HIToolbox
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
public import Foundation
internal import Host
internal import OrderedCollections
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct KeyboardLayout: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case selected
        case asciiCapable
        case selectedOrASCII
        case installed(id: String)

        @MainActor fileprivate var inputs: [TISInputSource] {
            switch self {
            case .selected, .selectedOrASCII: unsafe (TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()).map { [$0] } ?? []
            case .asciiCapable: unsafe (TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()).map { [$0] } ?? []
            case .installed(let id): unsafe TISCreateInputSourceList([kTISPropertyInputSourceID as String: id] as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource] ?? []
            }
        }
    }

    public struct InputSource: Codable, Hashable, Sendable {
        public let id: String
        public let modeID: String?
        public let localizedName: String?
        public let languages: [String]

        @MainActor public static var current: Self? { unsafe TISCopyCurrentKeyboardInputSource()?.takeRetainedValue().identity }
        @MainActor public static var selectable: [Self] { enabled().compactMap { $0.identity } }

        @MainActor public static func source(id: String) -> Self? { enabled(id: id).first?.identity }

        @MainActor private static func enabled(id: String? = nil) -> [TISInputSource] {
            var filter: [String: Any] = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String, kTISPropertyInputSourceIsSelectCapable as String: true]
            filter[kTISPropertyInputSourceID as String] = id
            return unsafe TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        }

        public static func changes() -> some AsyncSequence<Self?, Never> & Sendable { KeyboardLayout.inputSourceNotifications.readings { @MainActor in current } }

        @MainActor public func select() throws(KeyboardError) {
            let enabled = Self.enabled(id: id).first { input in input[property: kTISPropertyInputModeID] as? String == modeID }
            let status = enabled.map { TISSelectInputSource($0) } ?? OSStatus(paramErr)
            try KeyboardError.require(status == noErr, .inputSource(id: id, status))
        }
    }

    public struct DeadKey: Hashable, Sendable {
        fileprivate let map: Map
        fileprivate let state: UInt32

        public func hash(into hasher: inout Hasher) { hasher.combine(state) }
    }

    public struct Translation: Hashable, Sendable {
        public let text: String
        public let deadKey: DeadKey?

        fileprivate var stroke: Stroke.Text? { text.isEmpty ? deadKey.map { _ in .deadKey } : .unicode(text) }
    }

    fileprivate struct Map: Hashable, Sendable {
        static let adbKeys: Range<CGKeyCode> = 0..<128

        private let storage: [UCKeyboardLayout]
        private let byteCount: Int
        let keyboardType: CGEventSourceKeyboardType

        init(data: Data, keyboardType: CGEventSourceKeyboardType) {
            byteCount = data.count
            self.keyboardType = keyboardType
            let stride = MemoryLayout<UCKeyboardLayout>.stride
            var blocks = Array(repeating: UCKeyboardLayout(), count: (data.count + stride - 1) / stride)
            _ = blocks.withUnsafeMutableBytes { buffer in unsafe data.copyBytes(to: buffer) }
            storage = blocks
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.keyboardType == rhs.keyboardType && lhs.byteCount == rhs.byteCount
                && (lhs.storage.isTriviallyIdentical(to: rhs.storage)
                    || lhs.storage.withUnsafeBytes { left in rhs.storage.withUnsafeBytes { right in unsafe left.prefix(lhs.byteCount).elementsEqual(right.prefix(rhs.byteCount)) } })
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(keyboardType)
            hasher.combine(byteCount)
            storage.withUnsafeBytes { bytes in unsafe hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: bytes.prefix(byteCount))) }
        }

        func matches(_ data: Data, keyboardType: CGEventSourceKeyboardType) -> Bool {
            self.keyboardType == keyboardType && byteCount == data.count
                && storage.withUnsafeBytes { buffer in unsafe data.withUnsafeBytes { bytes in unsafe buffer.prefix(byteCount).elementsEqual(bytes) } }
        }

        func read(_ key: CGKeyCode, _ state: UInt32, after pending: UInt32 = 0, action: Int = kUCKeyActionDown, options: Int = 0) -> Translation? {
            withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { units in
                var (next, length) = (pending, 0)
                let status = storage.withUnsafeBufferPointer { layout in
                    unsafe UCKeyTranslate(layout.baseAddress, key, UInt16(action), state, keyboardType, OptionBits(options), &next, units.count, &length, units.baseAddress)
                }
                switch status {
                case noErr:
                    let deadKey = UInt16(truncatingIfNeeded: next) == 0 ? nil : DeadKey(map: self, state: next)
                    return length == 0 && deadKey == nil ? nil : unsafe Translation(text: String(decoding: units.prefix(length), as: UTF16.self), deadKey: deadKey)
                default: return nil
                }
            }
        }

        func legend(for key: CGKeyCode, _ state: UInt32) -> String? { read(key, state, action: kUCKeyActionDisplay, options: kUCKeyTranslateNoDeadKeysMask)?.text }

        func commandMoves() -> [CGKeyCode: CGKeyCode] {
            let plain = Dictionary(grouping: Self.adbKeys) { legend(for: $0, 0) }
            let moved = Self.adbKeys.lazy.compactMap { code -> (CGKeyCode, CGKeyCode)? in
                switch legend(for: code, KeyboardLayout.command).flatMap({ plain[$0] }) {
                case let keys? where keys.count == 1 && keys[0] != code: (code, keys[0])
                default: nil
                }
            }
            return Dictionary(uniqueKeysWithValues: moved)
        }
    }

    private final class Index: Sendable {
        let map: Map
        let moves = Mutex<[UInt32: [CGKeyCode: CGKeyCode]]>([:])
        let typing = Mutex(Paths())
        let shortcuts = Mutex(Paths())

        init(data: Data, keyboardType: CGEventSourceKeyboardType) { map = Map(data: data, keyboardType: keyboardType) }
    }

    @MainActor private static let compiled = NSCache<NSString, Index>()

    private static let columns = [Modifier.shift, .option].combinations(ofCount: 0...).map { held in
        let flags = CGEventFlags(held.map(\.key.flag))
        return (flags: flags, state: flags.layoutState)
    }
    private static let command = CGEventFlags.maskCommand.layoutState

    private let index: Index
    private var map: Map { index.map }

    public internal(set) var source: InputSource?
    public internal(set) var selectedSource: InputSource?

    @unsafe public init(data: Data, keyboardType: CGEventSourceKeyboardType) { index = Index(data: data, keyboardType: keyboardType) }

    package static var layoutChanges: some AsyncSequence<[Self], Never> & Sendable { inputSourceNotifications.readings { @MainActor in layouts() } }

    static var inputSourceNotifications: AsyncStream<Void> {
        let names = [kTISNotifySelectedKeyboardInputSourceChanged, kTISNotifyEnabledKeyboardInputSourcesChanged].compactMap(\.self).map { name in Notification.Name(name as String) }
        return DistributedNotificationCenter.notifications(named: Set(names)) { _ in () }
    }

    public var keyboardType: CGEventSourceKeyboardType { map.keyboardType }

    // --- [IDENTITY]

    public func matches(_ other: Self) -> Bool { map == other.map }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.matches(rhs) && lhs.source == rhs.source && lhs.selectedSource == rhs.selectedSource }

    // --- [TRANSLATION]

    public func translate(_ keyCode: CGKeyCode, flags: CGEventFlags = [], after deadKey: DeadKey? = nil) -> Translation? {
        let (key, state) = column(flags.layoutState)(keyCode)
        return map.read(key, state, after: deadKey.flatMap { pending in pending.map == map ? pending.state : nil } ?? 0)
    }

    public func legend(for keyCode: CGKeyCode, flags: CGEventFlags = []) -> String? {
        let (key, state) = column(flags.layoutState)(keyCode)
        return map.legend(for: key, state)
    }

    private func column(_ state: UInt32) -> (CGKeyCode) -> (CGKeyCode, UInt32) {
        switch state & Self.command {
        case 0, state: return { key in (key, state) }
        default:
            let moves = index.moves.withLock { layers -> [CGKeyCode: CGKeyCode] in
                switch layers[state] {
                case let cached?: return cached
                case nil:
                    let candidates = layers[Self.command] ?? map.commandMoves()
                    layers[Self.command] = candidates
                    let moved = candidates.filter { key, _ in map.read(key, Self.command).map { $0 == map.read(key, state) } == true }
                    layers[state] = moved
                    return moved
                }
            }
            return { key in moves[key].map { moved in (moved, state & ~Self.command) } ?? (key, state) }
        }
    }

    // --- [LOOKUP]

    private struct Paths: Sendable {
        private var entries: OrderedDictionary<Translation, (parent: Int?, stroke: Stroke)> = [:]
        private var cursor: Int?

        mutating func direct(_ character: Character, in layout: KeyboardLayout, layer: UInt32, foldingCase: Bool) -> Stroke? {
            populate(in: layout, layer: layer)
            func stroke(_ text: String) -> Stroke? { entries[Translation(text: text, deadKey: nil)].flatMap { entry in entry.parent == nil ? entry.stroke : nil } }
            let text = String(character)
            let lower = foldingCase ? character.lowercased() : text
            return lower == text ? stroke(text) : stroke(lower) ?? stroke(text)
        }

        mutating func typing(_ character: Character, in layout: KeyboardLayout) -> [Stroke]? {
            populate(in: layout, layer: 0)
            let target = Translation(text: String(character), deadKey: nil)
            var paths = self
            defer { self = paths }
            let steps = sequence(state: ()) { _ -> Int? in paths.cursor.flatMap { start in paths.entries.keys[start...].firstIndex { $0.deadKey != nil } } }
            steps.lazy.prefix { _ in paths.entries[target] == nil }.forEach { paths.expand($0, in: layout, layer: 0) }
            paths.cursor = paths.entries[target] == nil ? paths.entries.count : paths.cursor
            return paths.entries.index(forKey: target).map { last in
                let steps = paths.entries.values
                return sequence(first: last, next: { steps[$0].parent }).lazy.map { steps[$0].stroke }.reversed()
            }
        }

        private mutating func populate(in layout: KeyboardLayout, layer: UInt32) {
            switch cursor {
            case nil: expand(nil, in: layout, layer: layer)
            case .some: return
            }
        }

        private mutating func expand(_ parent: Int?, in layout: KeyboardLayout, layer: UInt32) {
            let pending = parent.flatMap { entries.keys[$0].deadKey?.state } ?? 0
            let columns = KeyboardLayout.columns.map { flags, state in (flags: flags, input: layout.column(layer | state)) }
            let hits = product(columns, Map.adbKeys).lazy.compactMap { column, code -> (Translation, (parent: Int?, stroke: Stroke))? in
                let (key, state) = column.input(code)
                return layout.map.read(key, state, after: pending).flatMap { typed in
                    let usable = typed.deadKey == nil ? typed.text.count == 1 : typed.text.isEmpty
                    return usable ? (typed, (parent, Stroke(code: code, flags: column.flags, text: typed.stroke))) : nil
                }
            }
            entries.merge(hits, uniquingKeysWith: { first, _ in first })
            cursor = parent.map { $0 + 1 } ?? 0
        }
    }

    public func strokes(typing character: Character, holding modifiers: Set<Modifier> = []) -> [Stroke]? {
        let strokes = modifiers.isDisjoint(with: [.command, .control]) ? index.typing.withLock { $0.typing(character, in: self) } : stroke(forShortcut: character, holding: modifiers).map { [$0] }
        let held = CGEventFlags(modifiers.lazy.map(\.key.flag))
        return held.isEmpty
            ? strokes
            : strokes?.lazy.reductions((deadKey: DeadKey?.none, stroke: Stroke?.none)) { previous, stroke in
                let flags = stroke.flags.union(held)
                let typed = translate(stroke.code, flags: flags, after: previous.deadKey)
                return (typed?.deadKey, Stroke(code: stroke.code, flags: flags, text: typed?.stroke))
            }.compactMap(\.stroke)
    }

    package static func strokes<Layouts: Sequence<Self>>(for character: Character, holding modifiers: Set<Modifier>, on maps: (primary: Self?, layouts: Layouts)) -> [Stroke]? {
        modifiers.isDisjoint(with: [.command, .control])
            ? maps.primary?.strokes(typing: character, holding: modifiers) : maps.layouts.firstNonNil { layout in layout.stroke(forShortcut: character, holding: modifiers) }.map { [$0] }
    }

    package func stroke(forShortcut character: Character, holding modifiers: Set<Modifier>) -> Stroke? {
        modifiers.contains(.command)
            ? index.shortcuts.withLock { $0.direct(character, in: self, layer: Self.command, foldingCase: true) }
            : index.typing.withLock { $0.direct(character, in: self, layer: 0, foldingCase: modifiers.contains(.control)) }
    }

    // --- [INPUT_SOURCES]

    @MainActor public static func current(from source: Source = .selected, keyboardType: CGEventSourceKeyboardType? = nil) -> Self? {
        let type = keyboardType ?? CGEventSourceKeyboardType(LMGetKbdType())
        let selected = InputSource.current
        @MainActor func first(_ source: Source) -> Self? { source.inputs.firstNonNil { Self($0, selected: selected, keyboardType: type) } }
        return first(source) ?? (source == .selectedOrASCII ? first(.asciiCapable) : nil)
    }

    @MainActor public static func layouts(from source: Source = .selectedOrASCII, keyboardType: CGEventSourceKeyboardType? = nil) -> [Self] {
        candidates(from: source, keyboardType: keyboardType).layouts
    }

    @MainActor public static func candidates(from source: Source, keyboardType: CGEventSourceKeyboardType? = nil) -> (primary: Self?, layouts: [Self]) {
        let type = keyboardType ?? CGEventSourceKeyboardType(LMGetKbdType())
        let selected = InputSource.current
        @MainActor func resolve(_ input: TISInputSource) -> Self? { Self(input, selected: selected, keyboardType: type) }
        let primary = source.inputs.compactMap(resolve)
        let fallback = source == .selectedOrASCII ? Source.asciiCapable.inputs.compactMap(resolve) : []
        return (primary.first, fallback.isEmpty && primary.count <= 1 ? primary : chain(primary, fallback).uniqued(on: \.map))
    }

    @MainActor private init?(_ input: TISInputSource, selected: InputSource?, keyboardType: CGEventSourceKeyboardType) {
        switch input[property: kTISPropertyUnicodeKeyLayoutData] as? Data {
        case nil: return nil
        case let data?:
            source = input.identity
            selectedSource = selected
            let key = source?.id as NSString?
            switch (key, key.flatMap { Self.compiled.object(forKey: $0) }) {
            case (_, let cached?) where cached.map.matches(data, keyboardType: keyboardType): index = cached
            case (let id?, _):
                index = Index(data: data, keyboardType: keyboardType)
                Self.compiled.setObject(index, forKey: id, cost: data.count)
            case (nil, _): index = Index(data: data, keyboardType: keyboardType)
            }
        }
    }

    public static func inputSourceChanges(from source: Source = .selected, keyboardType: CGEventSourceKeyboardType? = nil) -> some AsyncSequence<Self?, Never> & Sendable {
        inputSourceNotifications.readings { @MainActor in current(from: source, keyboardType: keyboardType) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor extension TISInputSource {
    fileprivate var identity: KeyboardLayout.InputSource? {
        (self[property: kTISPropertyInputSourceID] as? String).map { id in
            KeyboardLayout.InputSource(
                id: id, modeID: self[property: kTISPropertyInputModeID] as? String, localizedName: self[property: kTISPropertyLocalizedName] as? String,
                languages: self[property: kTISPropertyInputSourceLanguages] as? [String] ?? [])
        }
    }

    fileprivate subscript(property key: CFString) -> CFTypeRef? {
        withExtendedLifetime(self) { input in unsafe TISGetInputSourceProperty(input, key).map { pointer in unsafe Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue() } }
    }
}
