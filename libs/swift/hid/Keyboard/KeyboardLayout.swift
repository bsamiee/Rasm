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
            case .selected: [selected].compactMap(\.self)
            case .asciiCapable: [ascii].compactMap(\.self)
            case .selectedOrASCII: [selected, ascii].compactMap(\.self)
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
                let typed = unsafe Translation(text: String(decoding: units.prefix(length), as: UTF16.self), deadKey: UInt16(truncatingIfNeeded: next) == 0 ? nil : DeadKey(map: self, state: next))
                return status == noErr && typed.stroke != nil ? typed : nil
            }
        }

        func legend(for key: CGKeyCode, _ state: UInt32) -> String? { read(key, state, action: kUCKeyActionDisplay, options: kUCKeyTranslateNoDeadKeysMask)?.text }

        func input(for key: CGKeyCode, _ state: UInt32, moving moves: [UInt32: [CGKeyCode: CGKeyCode]]) -> (key: CGKeyCode, state: UInt32) {
            moves[state]?[key].map { moved in (moved, state & ~CGEventFlags.maskCommand.layoutState) } ?? (key, state)
        }
    }

    @MainActor private static var cache = BoundedCache<Map, Self>(capacity: 16)
    private static let keys: Range<CGKeyCode> = 0..<128

    private let map: Map
    private let moves: [UInt32: [CGKeyCode: CGKeyCode]]
    private let standard: [Character: [Stroke]]
    private let command: [Character: [Stroke]]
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
        let states = [[.maskShift], [.maskAlternate], [.maskShift, .maskAlternate]].map { (held: CGEventFlags) in command | held.layoutState }
        (self.map, moves) = (map, Dictionary(uniqueKeysWithValues: states.map { state in (state, positions.filter { key, _ in map.read(key, state) == map.read(key, command) }) }))
        (standard, self.command) = (Self.strokes(on: map, 0, moving: moves), Self.strokes(on: map, command, moving: moves))
    }

    private static func legends(on map: Map, _ state: UInt32) -> [CGKeyCode: String] {
        Dictionary(uniqueKeysWithValues: keys.compactMap { key in map.legend(for: key, state).map { text in (key, text) } })
    }

    private static func strokes(on map: Map, _ layer: UInt32, moving moves: [UInt32: [CGKeyCode: CGKeyCode]]) -> [Character: [Stroke]] {
        let columns = [Modifier.shift, .option].combinations(ofCount: 0...).map { held in
            let flags = CGEventFlags(held.map(\.key.flag))
            return (flags: flags, state: layer | flags.layoutState)
        }
        let inputs = product(columns, keys).map { column, key in (stroke: Stroke(code: key, flags: column.flags), read: map.input(for: key, column.state, moving: moves)) }
        let levels = sequence(state: (open: [(state: UInt32.zero, strokes: [Stroke]())], seen: Set<UInt32>())) { walk -> [(typed: Translation, strokes: [Stroke])]? in
            let hits = walk.open.flatMap { prefix in
                inputs.compactMap { input in
                    map.read(input.read.key, input.read.state, after: prefix.state).map { typed in
                        (typed: typed, strokes: prefix.strokes + [Stroke(code: input.stroke.code, flags: input.stroke.flags, text: typed.stroke)])
                    }
                }
            }
            walk.open = hits.compactMap { typed, strokes in typed.text.isEmpty ? typed.deadKey.map { deadKey in (deadKey.state, strokes) } : nil }.filter { state, _ in walk.seen.insert(state).inserted
            }
            return hits.isEmpty ? nil : hits
        }
        return Dictionary(
            levels.joined().compactMap { typed, strokes in typed.deadKey == nil && typed.text.count == 1 ? typed.text.first.map { character in (character, strokes) } : nil },
            uniquingKeysWith: { shortest, _ in shortest })
    }

    public var keyboardType: CGEventSourceKeyboardType { map.keyboardType }

    public func matches(_ other: Self) -> Bool { map == other.map }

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
        return strokes(for: character, holding: modifiers) { _ in true }?.reductions((deadKey: DeadKey?.none, stroke: Stroke?.none)) { previous, stroke in
            let flags = stroke.flags.union(held)
            let typed = translate(stroke.code, flags: flags, after: previous.deadKey)
            return (typed?.deadKey, Stroke(code: stroke.code, flags: flags, text: typed?.stroke))
        }.compactMap(\.stroke)
    }

    func stroke(forShortcut character: Character, holding modifiers: Set<Modifier>) -> Stroke? { strokes(for: character, holding: modifiers) { strokes in strokes.count == 1 }?.first }

    private func strokes(for character: Character, holding modifiers: Set<Modifier>, where accepted: ([Stroke]) -> Bool) -> [Stroke]? {
        let candidates = modifiers.isDisjoint(with: [.command, .control]) ? [character] : Array(character.lowercased()) + [character]
        let typed = modifiers.contains(.command) ? command : standard
        return candidates.firstNonNil { candidate in typed[candidate].flatMap { strokes in accepted(strokes) ? strokes : nil } }
    }

    // --- [INPUT_SOURCES]

    @MainActor public static func current(from source: Source = .selected, keyboardType: CGEventSourceKeyboardType? = nil) -> Self? {
        source.inputs.firstNonNil { input in Self(input, keyboardType: keyboardType) }
    }

    @MainActor public static func layouts(from source: Source = .selectedOrASCII, keyboardType: CGEventSourceKeyboardType? = nil) -> [Self] {
        source.inputs.compactMap { input in Self(input, keyboardType: keyboardType) }
    }

    @MainActor private init?(_ input: TISInputSource, keyboardType: CGEventSourceKeyboardType?) {
        switch (input[property: kTISPropertyUnicodeKeyLayoutData] as CFData?).map({ data in Map(data: data as Data, keyboardType: keyboardType ?? CGEventSourceKeyboardType(LMGetKbdType())) }) {
        case let map?:
            self = Self.cache.value(forKey: map) { Self(map) }
            (source, selectedSource) = (input.identity, unsafe TISCopyCurrentKeyboardInputSource()?.takeRetainedValue().identity)
        case nil: return nil
        }
    }

    static var inputSourceNotifications: some AsyncSequence<Void, Never> & Sendable {
        let names = [kTISNotifySelectedKeyboardInputSourceChanged, kTISNotifyEnabledKeyboardInputSourcesChanged].compactMap(\.self).map { name in Notification.Name(name as String) }
        let changes = DistributedNotificationCenter.notifications(named: Set(names)) { _ in () }
        return chain([()].async, changes)
    }

    public static func inputSourceChanges(from source: Source = .selected, keyboardType: CGEventSourceKeyboardType? = nil) -> some AsyncSequence<Self?, Never> & Sendable {
        inputSourceNotifications.map { @MainActor @Sendable _ in current(from: source, keyboardType: keyboardType) }.removeDuplicates()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TISInputSource {
    fileprivate var identity: KeyboardLayout.InputSource? {
        (self[property: kTISPropertyInputSourceID] as CFString?).map { id in
            KeyboardLayout.InputSource(
                id: id as String, modeID: (self[property: kTISPropertyInputModeID] as CFString?).map { mode in mode as String },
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
