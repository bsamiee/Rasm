internal import Algorithms
internal import Carbon.HIToolbox
internal import Concurrency
internal import Containers
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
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

    public struct InputSource: Equatable, Sendable {
        public let id: String
        public let modeID: String?
        public let localizedName: String?
        public let languages: [String]

        @MainActor public static var current: Self? { unsafe TISCopyCurrentKeyboardInputSource()?.takeRetainedValue().identity }
        @MainActor public static var selectable: [Self] { enabled.compactMap(\.identity) }

        @MainActor private static var enabled: [TISInputSource] {
            let filter: [String: Any] = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String, kTISPropertyInputSourceIsSelectCapable as String: true]
            return unsafe TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        }

        public static func changes() -> some AsyncSequence<Self?, Never> & Sendable { KeyboardLayout.inputSourceNotifications.readings { @MainActor in current } }

        @MainActor public func select() throws(KeyboardError) {
            let enabled = Self.enabled.first { input in input.identity.map { other in other.id == id && other.modeID == modeID } == true }
            switch enabled.map({ input in TISSelectInputSource(input) }) ?? OSStatus(paramErr) {
            case noErr: ()
            case let status: throw .inputSource(id: id, status)
            }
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
        let words: [UInt32]
        let byteCount: Int
        let keyboardType: CGEventSourceKeyboardType

        init(data: Data, keyboardType: CGEventSourceKeyboardType) {
            byteCount = data.count
            self.keyboardType = keyboardType
            let stride = MemoryLayout<UInt32>.stride
            var storage = [UInt32](repeating: 0, count: (data.count + stride - 1) / stride)
            _ = storage.withUnsafeMutableBytes { buffer in unsafe data.copyBytes(to: buffer) }
            words = storage
        }

        func read(_ key: CGKeyCode, _ state: UInt32, after pending: UInt32 = 0, action: Int = kUCKeyActionDown, options: Int = 0) -> Translation? {
            withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { units in
                var (next, length) = (pending, 0)
                let status = words.withUnsafeBytes { bytes in
                    unsafe UCKeyTranslate(
                        bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self), key, UInt16(action), state, keyboardType, OptionBits(options), &next, units.count, &length, units.baseAddress
                    )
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

        func legends(for keys: Range<CGKeyCode>, _ state: UInt32) -> [CGKeyCode: String] {
            Dictionary(uniqueKeysWithValues: keys.compactMap { key in legend(for: key, state).map { text in (key, text) } })
        }
    }

    private final class Index: Sendable {
        let moves = Mutex(BoundedCache<UInt32, [CGKeyCode: CGKeyCode]>())
        let direct = Mutex(BoundedCache<UInt32, OrderedDictionary<Translation, [Stroke]>>())
        let composed = Mutex(BoundedCache<UInt32, OrderedDictionary<Translation, [Stroke]>>())
    }

    @MainActor private static var cache = BoundedCache<Map, Self>(capacity: 16)

    private static let keys: Range<CGKeyCode> = 0..<128
    private static let columns = [Modifier.shift, .option].combinations(ofCount: 0...).map { held in CGEventFlags(held.map(\.key.flag)) }
    private static let command = CGEventFlags.maskCommand.layoutState

    private let map: Map
    private let index = Index()

    public internal(set) var source: InputSource?
    public internal(set) var selectedSource: InputSource?

    @unsafe public init(data: Data, keyboardType: CGEventSourceKeyboardType) { self.init(Map(data: data, keyboardType: keyboardType)) }

    private init(_ map: Map) { self.map = map }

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
        let (key, state) = input(for: keyCode, flags.layoutState)
        return map.read(key, state, after: deadKey.flatMap { pending in pending.map == map ? pending.state : nil } ?? 0)
    }

    public func legend(for keyCode: CGKeyCode, flags: CGEventFlags = []) -> String? {
        let (key, state) = input(for: keyCode, flags.layoutState)
        return map.legend(for: key, state)
    }

    private func input(for key: CGKeyCode, _ state: UInt32) -> (key: CGKeyCode, state: UInt32) {
        let moved = state & Self.command != 0 && state != Self.command ? index.moves.value(forKey: state) { moves(in: state) }[key] : nil
        return moved.map { moved in (moved, state & ~Self.command) } ?? (key, state)
    }

    private func moves(in state: UInt32) -> [CGKeyCode: CGKeyCode] {
        let (plain, commanded) = (map.legends(for: Self.keys, 0), map.legends(for: Self.keys, Self.command))
        let typing = Dictionary(grouping: plain, by: \.value)
        return commanded.compactMapKeyedValues { key, text -> CGKeyCode? in
            switch (typing[text], map.read(key, Self.command)) {
            case (let keys?, let typed?) where keys.count == 1 && text != plain[key] && typed == map.read(key, state): keys.first?.key
            default: nil
            }
        }
    }

    // --- [LOOKUP]

    public func strokes(typing character: Character, holding modifiers: Set<Modifier> = []) -> [Stroke]? {
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return strokes(for: character, holding: modifiers, composing: modifiers.isDisjoint(with: [.command, .control]))?.reductions((deadKey: DeadKey?.none, stroke: Stroke?.none)) {
            previous, stroke in
            let flags = stroke.flags.union(held)
            let typed = translate(stroke.code, flags: flags, after: previous.deadKey)
            return (typed?.deadKey, Stroke(code: stroke.code, flags: flags, text: typed?.stroke))
        }.compactMap(\.stroke)
    }

    package static func strokes(for character: Character, holding modifiers: Set<Modifier>, on maps: (primary: Self?, layouts: [Self])) -> [Stroke]? {
        modifiers.isDisjoint(with: [.command, .control])
            ? maps.primary?.strokes(typing: character, holding: modifiers) : maps.layouts.firstNonNil { layout in layout.stroke(forShortcut: character, holding: modifiers) }.map { [$0] }
    }

    package func stroke(forShortcut character: Character, holding modifiers: Set<Modifier>) -> Stroke? { strokes(for: character, holding: modifiers, composing: false)?.first }

    private func strokes(for character: Character, holding modifiers: Set<Modifier>, composing: Bool) -> [Stroke]? {
        let layer = modifiers.contains(.command) ? CGEventFlags.maskCommand.layoutState : 0
        let direct = index.direct.value(forKey: layer) { paths(through: inputs(in: layer), after: [(0, [])]) }
        func lookup(_ key: Character) -> [Stroke]? {
            let typed = Translation(text: String(key), deadKey: nil)
            return direct[typed] ?? (composing ? index.composed.value(forKey: layer) { composed(in: layer, after: direct) }[typed] : nil)
        }
        let lower = modifiers.isDisjoint(with: [.command, .control]) ? nil : character.lowercased()
        return switch lower {
        case let lower? where lower.count == 1 && lower.first != character: lower.first.flatMap(lookup) ?? lookup(character)
        default: lookup(character)
        }
    }

    private func inputs(in layer: UInt32) -> [(code: CGKeyCode, flags: CGEventFlags, key: CGKeyCode, state: UInt32)] {
        product(Self.columns, Self.keys).map { flags, code in
            let (key, state) = input(for: code, layer | flags.layoutState)
            return (code, flags, key, state)
        }
    }

    private func paths(
        through inputs: [(code: CGKeyCode, flags: CGEventFlags, key: CGKeyCode, state: UInt32)], after prefixes: [(state: UInt32, strokes: [Stroke])],
        excluding reached: OrderedDictionary<Translation, [Stroke]> = [:]
    ) -> OrderedDictionary<Translation, [Stroke]> {
        let hits = product(prefixes, inputs).lazy.compactMap { prefix, input -> (typed: Translation, prefix: [Stroke], stroke: Stroke)? in
            let typed = map.read(input.key, input.state, after: prefix.state)
            return typed.flatMap { typed in reached[typed] == nil ? (typed, prefix.strokes, Stroke(code: input.code, flags: input.flags, text: typed.stroke)) : nil }
        }
        return OrderedDictionary(uniqueKeysWithValues: hits.uniqued(on: \.typed).map { typed, prefix, stroke in (typed, prefix + [stroke]) })
    }

    private func composed(in layer: UInt32, after direct: OrderedDictionary<Translation, [Stroke]>) -> OrderedDictionary<Translation, [Stroke]> {
        let every = inputs(in: layer)
        let walk = sequence(first: (direct, direct)) { found, reached in
            let pending = found.compactMap { typed, strokes in typed.text.isEmpty ? typed.deadKey.map { deadKey in (state: deadKey.state, strokes: strokes) } : nil }
            let next = paths(through: every, after: pending, excluding: reached)
            return next.isEmpty ? nil : (next, reached.merging(next) { first, _ in first })
        }
        return walk.reduce(direct) { _, step in step.1 }
    }

    // --- [INPUT_SOURCES]

    @MainActor public static func current(from source: Source = .selected, keyboardType: CGEventSourceKeyboardType? = nil) -> Self? { layouts(from: source, keyboardType: keyboardType).first }

    @MainActor public static func layouts(from source: Source = .selectedOrASCII, keyboardType: CGEventSourceKeyboardType? = nil) -> [Self] {
        candidates(from: source, keyboardType: keyboardType).layouts
    }

    @MainActor public static func candidates(from source: Source, keyboardType: CGEventSourceKeyboardType? = nil) -> (primary: Self?, layouts: [Self]) {
        let resolve = resolver(keyboardType)
        let primary = source.inputs.compactMap(resolve)
        let fallback = source == .selectedOrASCII ? Source.asciiCapable.inputs.compactMap(resolve) : []
        return (primary.first, Array(chain(primary, fallback).uniqued(on: \.map)))
    }

    public static func inputSourceChanges(from source: Source = .selected, keyboardType: CGEventSourceKeyboardType? = nil) -> some AsyncSequence<Self?, Never> & Sendable {
        inputSourceNotifications.readings { @MainActor in current(from: source, keyboardType: keyboardType) }
    }

    @MainActor private static func resolver(_ keyboardType: CGEventSourceKeyboardType?) -> (TISInputSource) -> Self? {
        let type = keyboardType ?? CGEventSourceKeyboardType(LMGetKbdType())
        let selected = InputSource.current
        return { input in
            (input[property: kTISPropertyUnicodeKeyLayoutData] as? Data).map { data in
                let map = Map(data: data, keyboardType: type)
                var layout = cache.value(forKey: map) { Self(map) }
                (layout.source, layout.selectedSource) = (input.identity, selected)
                return layout
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TISInputSource {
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
