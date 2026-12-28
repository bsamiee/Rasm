internal import Algorithms
internal import AsyncAlgorithms
internal import Carbon.HIToolbox
internal import Containers
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Foundation
internal import Host
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct KeyboardLayout: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case selected
        case asciiCapable
        case selectedOrASCII
        case installed(id: String)

        @MainActor fileprivate var inputs: [TISInputSource] {
            var selected: TISInputSource? { unsafe TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() }
            var ascii: TISInputSource? { unsafe TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() }
            return switch self {
            case .selected, .selectedOrASCII: [selected].compactMap(\.self)
            case .asciiCapable: [ascii].compactMap(\.self)
            case .installed(let id): unsafe TISCreateInputSourceList([kTISPropertyInputSourceID as String: id] as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource] ?? []
            }
        }
    }

    public struct InputSource: Equatable, Sendable {
        public let id: String
        public let modeID: String?
        public let localizedName: String?
        public let languages: [String]

        @MainActor public static var selectable: [Self] {
            let filter: [String: Any] = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String, kTISPropertyInputSourceIsSelectCapable as String: true]
            let inputs = unsafe TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource]
            return inputs?.compactMap(\.identity) ?? []
        }

        @MainActor public func select() throws(KeyboardError) {
            switch Source.installed(id: id).inputs.first.map({ input in TISSelectInputSource(input) }) ?? OSStatus(paramErr) {
            case noErr: ()
            case let status: throw .inputSource(id: id, status)
            }
        }
    }

    public struct DeadKey: Equatable, Sendable {
        fileprivate let map: Map
        fileprivate let state: UInt32
    }

    public struct Translation: Equatable, Sendable {
        public let text: String
        public let deadKey: DeadKey?

        fileprivate var stroke: Stroke.Text? { text.isEmpty ? deadKey.map { _ in .deadKey } : .unicode(text) }
    }

    fileprivate struct Map: Hashable, Sendable {
        let data: Data
        let keyboardType: CGEventSourceKeyboardType

        func read(_ key: CGKeyCode, _ state: UInt32, after pending: UInt32 = 0, action: Int = kUCKeyActionDown, options: Int = 0) -> Translation? {
            withUnsafeTemporaryAllocation(of: UniChar.self, capacity: 255) { units in
                var (next, length) = (pending, 0)
                let status = unsafe data.withUnsafeBytes { bytes in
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

        func input(for key: CGKeyCode, _ state: UInt32, moving moves: [UInt32: [CGKeyCode: CGKeyCode]]) -> (key: CGKeyCode, state: UInt32) {
            moves[state]?[key].map { moved in (moved, state & ~CGEventFlags.maskCommand.layoutState) } ?? (key, state)
        }
    }

    private struct Level: Sendable {
        let characters: [Character: [Stroke]]
        let pending: [(state: UInt32, strokes: [Stroke])]
    }

    private final class Index: Sendable {
        let direct = Mutex(BoundedCache<UInt32, Level>())
        let composed = Mutex(BoundedCache<UInt32, [Character: [Stroke]]>())
    }

    @MainActor private static var cache = BoundedCache<Map, Self>(capacity: 16)
    private static let keys: Range<CGKeyCode> = 0..<128
    private static let columns = [Modifier.shift, .option].combinations(ofCount: 0...).map { held in CGEventFlags(held.map(\.key.flag)) }

    private let map: Map
    private let moves: [UInt32: [CGKeyCode: CGKeyCode]]
    private let index = Index()
    public private(set) var source: InputSource?
    public private(set) var selectedSource: InputSource?

    @unsafe public init(data: Data, keyboardType: CGEventSourceKeyboardType) { self.init(Map(data: data, keyboardType: keyboardType)) }

    private init(_ map: Map) {
        let command = CGEventFlags.maskCommand.layoutState
        let (plain, commanded) = (Self.legends(on: map, 0), Self.legends(on: map, command))
        let typing = Dictionary(grouping: plain, by: \.value)
        let positions = commanded.compactMapKeyedValues { key, text -> CGKeyCode? in
            switch typing[text] {
            case let keys? where text != plain[key] && keys.count == 1: keys.first?.key
            default: nil
            }
        }
        let states = Self.columns.dropFirst().map { held in command | held.layoutState }
        (self.map, moves) = (map, Dictionary(uniqueKeysWithValues: states.map { state in (state, positions.filter { key, _ in map.read(key, state) == map.read(key, command) }) }))
    }

    private static func legends(on map: Map, _ state: UInt32) -> [CGKeyCode: String] {
        Dictionary(uniqueKeysWithValues: keys.compactMap { key in map.legend(for: key, state).map { text in (key, text) } })
    }

    private func level(_ layer: UInt32, after prefixes: [(state: UInt32, strokes: [Stroke])]) -> Level {
        let inputs = product(Self.columns, Self.keys).map { flags, key in (stroke: Stroke(code: key, flags: flags), read: map.input(for: key, layer | flags.layoutState, moving: moves)) }
        let hits = prefixes.flatMap { prefix in
            inputs.compactMap { input in
                map.read(input.read.key, input.read.state, after: prefix.state).map { typed in
                    (typed: typed, strokes: prefix.strokes + [Stroke(code: input.stroke.code, flags: input.stroke.flags, text: typed.stroke)])
                }
            }
        }
        let characters = hits.compactMap { typed, strokes in typed.deadKey == nil && typed.text.count == 1 ? typed.text.first.map { character in (character, strokes) } : nil }
        let pending = hits.compactMap { typed, strokes in typed.text.isEmpty ? typed.deadKey.map { deadKey in (deadKey.state, strokes) } : nil }
        return Level(characters: Dictionary(characters, uniquingKeysWith: { first, _ in first }), pending: pending)
    }

    private func composed(_ layer: UInt32, after direct: Level) -> [Character: [Stroke]] {
        let levels = sequence(state: (open: direct.pending, seen: Set<UInt32>())) { walk -> [Character: [Stroke]]? in
            let pending = walk.open.filter { state, _ in walk.seen.insert(state).inserted }
            let next = pending.isEmpty ? nil : level(layer, after: pending)
            walk.open = next?.pending ?? []
            return next?.characters
        }
        return levels.reduce([:]) { earlier, later in earlier.merging(later, uniquingKeysWith: { shortest, _ in shortest }) }
    }

    public var keyboardType: CGEventSourceKeyboardType { map.keyboardType }

    public func matches(_ other: Self) -> Bool { map == other.map }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.matches(rhs) && lhs.source == rhs.source && lhs.selectedSource == rhs.selectedSource }

    // --- [TRANSLATION]

    public func translate(_ keyCode: CGKeyCode, flags: CGEventFlags = [], after deadKey: DeadKey? = nil) -> Translation? {
        let input = map.input(for: keyCode, flags.layoutState, moving: moves)
        return map.read(input.key, input.state, after: deadKey.flatMap { pending in pending.map == map ? pending.state : nil } ?? 0)
    }

    public func legend(for keyCode: CGKeyCode, flags: CGEventFlags = []) -> String? {
        let input = map.input(for: keyCode, flags.layoutState, moving: moves)
        return map.legend(for: input.key, input.state)
    }

    public func strokes(typing character: Character, holding modifiers: Set<Modifier> = []) -> [Stroke]? {
        let held = CGEventFlags(modifiers.map(\.key.flag))
        return strokes(for: character, holding: modifiers, composing: true)?.reductions((deadKey: DeadKey?.none, stroke: Stroke?.none)) { previous, stroke in
            let flags = stroke.flags.union(held)
            let typed = translate(stroke.code, flags: flags, after: previous.deadKey)
            return (typed?.deadKey, Stroke(code: stroke.code, flags: flags, text: typed?.stroke))
        }.compactMap(\.stroke)
    }

    package func stroke(forShortcut character: Character, holding modifiers: Set<Modifier>) -> Stroke? { strokes(for: character, holding: modifiers, composing: false)?.first }

    private func strokes(for character: Character, holding modifiers: Set<Modifier>, composing: Bool) -> [Stroke]? {
        let layer = modifiers.contains(.command) ? CGEventFlags.maskCommand.layoutState : 0
        let direct = index.direct.value(forKey: layer) { level(layer, after: [(0, [])]) }
        func lookup(_ key: Character) -> [Stroke]? { direct.characters[key] ?? (composing ? index.composed.value(forKey: layer) { composed(layer, after: direct) }[key] : nil) }
        let lower = modifiers.isDisjoint(with: [.command, .control]) ? nil : character.lowercased()
        return switch lower {
        case let lower? where lower.count == 1 && lower.first != character: lower.first.flatMap(lookup) ?? lookup(character)
        default: lookup(character)
        }
    }

    // --- [INPUT_SOURCES]

    @MainActor public static func current(from source: Source = .selected, keyboardType: CGEventSourceKeyboardType? = nil) -> Self? {
        let resolve = resolver(keyboardType)
        return source.inputs.firstNonNil(resolve) ?? (source == .selectedOrASCII ? Source.asciiCapable.inputs.firstNonNil(resolve) : nil)
    }

    @MainActor public static func layouts(from source: Source = .selectedOrASCII, keyboardType: CGEventSourceKeyboardType? = nil) -> [Self] {
        candidates(from: source, keyboardType: keyboardType).layouts
    }

    @MainActor package static func candidates(from source: Source, keyboardType: CGEventSourceKeyboardType?) -> (primary: Self?, layouts: [Self]) {
        let resolve = resolver(keyboardType)
        let primary = source.inputs.compactMap(resolve)
        let fallback = source == .selectedOrASCII ? Source.asciiCapable.inputs.filter { input in !primary.contains { $0.source?.id == input.identifier } } : []
        return (primary.first, primary + fallback.compactMap(resolve))
    }

    @MainActor private static func resolver(_ keyboardType: CGEventSourceKeyboardType?) -> (TISInputSource) -> Self? {
        let type = keyboardType ?? CGEventSourceKeyboardType(LMGetKbdType())
        let selected = unsafe TISCopyCurrentKeyboardInputSource()?.takeRetainedValue().identity
        return { input in
            (input[property: kTISPropertyUnicodeKeyLayoutData] as CFData?).map { data in
                let map = Map(data: data as Data, keyboardType: type)
                var layout = cache.value(forKey: map) { Self(map) }
                (layout.source, layout.selectedSource) = (input.identity, selected)
                return layout
            }
        }
    }

    static var inputSourceNotifications: some AsyncSequence<Void, Never> & Sendable {
        let names = [kTISNotifySelectedKeyboardInputSourceChanged, kTISNotifyEnabledKeyboardInputSourcesChanged].compactMap(\.self).map { name in Notification.Name(name as String) }
        return DistributedNotificationCenter.notifications(named: Set(names)) { _ in () }
    }

    public static func inputSourceChanges(from source: Source = .selected, keyboardType: CGEventSourceKeyboardType? = nil) -> some AsyncSequence<Self?, Never> & Sendable {
        chain([()].async, inputSourceNotifications).map { @MainActor @Sendable _ in current(from: source, keyboardType: keyboardType) }.removeDuplicates()
    }

    package static var layoutChanges: some AsyncSequence<[Self], Never> & Sendable { chain([()].async, inputSourceNotifications).map { @MainActor @Sendable _ in layouts() }.removeDuplicates() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TISInputSource {
    fileprivate var identifier: String? { (self[property: kTISPropertyInputSourceID] as CFString?).map { id in id as String } }

    fileprivate var identity: KeyboardLayout.InputSource? {
        identifier.map { id in
            KeyboardLayout.InputSource(
                id: id, modeID: (self[property: kTISPropertyInputModeID] as CFString?).map { mode in mode as String },
                localizedName: (self[property: kTISPropertyLocalizedName] as CFString?).map { name in name as String },
                languages: (self[property: kTISPropertyInputSourceLanguages] as CFArray?) as? [String] ?? [])
        }
    }

    fileprivate subscript<Value: AnyObject>(property key: CFString) -> Value? {
        withExtendedLifetime(self) { input in
            unsafe TISGetInputSourceProperty(input, key).map { (pointer: UnsafeMutableRawPointer) in unsafe Unmanaged<Value>.fromOpaque(pointer).takeUnretainedValue() }
        }
    }
}

extension CGEventSource {
    private static let secureInputLock = Mutex(())

    public static var isSecureInputEnabled: Bool { secureInputLock.withLock { _ in IsSecureEventInputEnabled() } }
}
