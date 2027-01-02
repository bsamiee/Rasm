public import AppKit
internal import Carbon.HIToolbox
public import Concurrency
internal import CoreFoundation
public import CoreGraphics
public import Encoding
internal import Foundation
internal import Host
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct SystemShortcut: Codable, Hashable, Sendable {
    private enum CodingKeys: CodingKey {
        case keyCode
        case modifiers
        case capsLock
    }

    @MainActor public final class Suspension {
        private var release: (@MainActor () -> Void)?

        public convenience init(includesAccessibility: Bool = false) {
            self.init(includesAccessibility: includesAccessibility) { mode in unsafe PushSymbolicHotKeyMode(mode).map { token in { @MainActor in unsafe PopSymbolicHotKeyMode(token) } } }
        }

        init(includesAccessibility: Bool, acquire: @MainActor (UInt32) -> (@MainActor () -> Void)?) {
            release = acquire(OptionBits(includesAccessibility ? kHIHotKeyModeAllDisabled : kHIHotKeyModeAllDisabledExceptUniversalAccess))
        }

        isolated deinit { cancel() }

        public var hasRequest: Bool { release != nil }

        public func cancel() { release.take()?() }
    }

    public let keyCode: CGKeyCode

    private let mask: CGEventFlags.RawValue

    public init(keyCode: CGKeyCode, modifiers: Set<Modifier> = [], capsLock: Bool = false) {
        self.init(keyCode: keyCode, mask: CGEventFlags(modifiers).union(capsLock ? .maskAlphaShift : []).rawValue)
    }

    public init(keyCode: CGKeyCode, flags: CGEventFlags, functionHeld: Bool = false) {
        let synthesized = !functionHeld && flags.contains(.maskSecondaryFn) && Key.Special.byCode[keyCode]?.synthesizesFunctionModifier == true
        self.init(keyCode: keyCode, mask: flags.normalizedModifiers.intersection(.shortcutModifiers).subtracting(synthesized ? .maskSecondaryFn : []).rawValue)
    }

    public init?(event: CGEvent, functionHeld: Bool = false) {
        self.init([.keyDown, .keyUp].contains(event.type) ? CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)) : nil, event.flags, functionHeld: functionHeld)
    }

    public init?(event: NSEvent, functionHeld: Bool = false) { self.init([.keyDown, .keyUp].contains(event.type) ? event.keyCode : nil, CGEventFlags(event.modifierFlags), functionHeld: functionHeld) }

    private init?(_ pressed: CGKeyCode?, _ flags: CGEventFlags, functionHeld: Bool) {
        switch pressed {
        case let code? where code != Key.unmappedCode: self.init(keyCode: code, flags: flags, functionHeld: functionHeld)
        case .some, nil: return nil
        }
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            keyCode: fields.decode(CGKeyCode.self, forKey: .keyCode), modifiers: fields.decode(Set<Modifier>.self, forKey: .modifiers),
            capsLock: fields.decodeIfPresent(Bool.self, forKey: .capsLock) ?? false)
    }

    public var flags: CGEventFlags { CGEventFlags(rawValue: mask) }
    public var modifiers: Set<Modifier> { flags.modifiers }
    public var capsLock: Bool { flags.contains(.maskAlphaShift) }
    public var chord: KeyChord { KeyChord(Key.Special.byCode[keyCode].map(Key.special) ?? .code(keyCode), modifiers) }

    var ignoringCapsLock: Self { Self(keyCode: keyCode, mask: flags.subtracting(.maskAlphaShift).rawValue) }

    public func matches(_ event: Self) -> Bool { self == event || self == event.ignoringCapsLock }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(keyCode, forKey: .keyCode)
        try fields.encode(modifiers, forKey: .modifiers)
        try fields.encodeIfPresent(capsLock ? true : nil, forKey: .capsLock)
    }

    @MainActor public static var reserved: Set<Self> {
        get throws(KeyboardError) {
            let listed = try unsafe KeyboardError.checking(as: KeyboardError.symbolicHotKeys) { (listed: inout Unmanaged<CFArray>?) -> OSStatus in unsafe CopySymbolicHotKeys(&listed) }
            return try reserved(in: unsafe listed.takeRetainedValue())
        }
    }

    static func reserved(in list: CFArray) throws(KeyboardError) -> Set<Self> {
        let invalid = KeyboardError.symbolicHotKeys(OSStatus(paramErr))
        let entries = try KeyboardError.require(list as? [[String: Any]], or: invalid)
        let shortcuts = try entries.map { entry throws(KeyboardError) -> Self? in
            let enabled = entry[kHISymbolicHotKeyEnabled].flatMap { decodedProperty($0, as: Bool.self) }
            let code: CGKeyCode? = RegistryEntry.integer(entry[kHISymbolicHotKeyCode])
            let modifiers: UInt32? = RegistryEntry.integer(entry[kHISymbolicHotKeyModifiers])
            return switch (enabled, code, modifiers) {
            case (false?, _, _), (true?, Key.unmappedCode?, _): nil
            case (true?, let code?, let modifiers?): Self(keyCode: code, flags: CGEventFlags(carbon: Int(modifiers)))
            default: throw invalid
            }
        }
        return Set(shortcuts.lazy.compactMap(\.self))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEventSource { @MainActor public static var isSecureInputEnabled: Bool { IsSecureEventInputEnabled() } }

// --- [RESERVATIONS] --------------------------------------------------------------------

extension SystemShortcut {
    @MemberwiseInit(.public) public struct Reservation: Codable, Hashable, Sendable {
        public let id: UInt32
        public let wasEnabled: Bool
    }

    @MainActor public struct Reservations<Failure: AggregateError & CancellableError> {
        private let read: @MainActor (UInt32) throws(Failure) -> Bool
        private let write: @MainActor (UInt32, Bool) throws(Failure) -> Void
        private let pending: @MainActor () throws(Failure) -> [Reservation]
        private let record: @MainActor ([Reservation], Bool) throws(Failure) -> Void
        private let refused: Failure

        public init(
            read: @escaping @MainActor (UInt32) throws(Failure) -> Bool, write: @escaping @MainActor (UInt32, Bool) throws(Failure) -> Void,
            pending: @escaping @MainActor () throws(Failure) -> [Reservation], record: @escaping @MainActor ([Reservation], Bool) throws(Failure) -> Void, refused: Failure
        ) { (self.read, self.write, self.pending, self.record, self.refused) = (read, write, pending, record, refused) }

        public func claiming<Value>(_ desired: Set<UInt32>, _ install: (_ isRewritten: Bool) throws(Failure) -> Value) throws(Failure) -> Value {
            let saved = try Dictionary(pending().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let captured = try desired.union(saved.keys).sorted().map { id throws(Failure) in try Reservation(id: id, wasEnabled: read(id)) }
            let provisional = captured.map { current in saved[current.id] ?? current }
            let edits = zip(captured, provisional).compactMap { current, original -> (Reservation, Bool)? in
                let enabled = !desired.contains(original.id) && original.wasEnabled
                return enabled != current.wasEnabled ? (current, enabled) : nil
            }
            var attempted: [Reservation] = []
            do throws(Failure) {
                try record(provisional, true)
                try edits.forEach { current, enabled throws(Failure) in
                    try Failure.checkCancellation()
                    attempted.append(current)
                    try set(current.id, enabled: enabled)
                }
                try record(provisional.filter { entry in desired.contains(entry.id) }, false)
                return try install(!attempted.isEmpty)
            } catch {
                let failed = withTaskCancellationShield { attempted.compactMap(revert) }
                let retainedIDs = Set(saved.keys).union(failed.lazy.map(\.0.id))
                let retained = provisional.filter { entry in retainedIDs.contains(entry.id) }
                throw error.adding(failed.map(\.1) + [recording(retained)])
            }
        }

        public func restore() -> (restored: [UInt32], failures: [Failure]) {
            do throws(Failure) {
                let prior = try pending().sorted(using: KeyPathComparator(\.id))
                let failed = prior.compactMap(revert)
                let failedIDs = Set(failed.lazy.map(\.0.id))
                let restored = prior.compactMap { entry in failedIDs.contains(entry.id) ? nil : entry.id }
                return (restored, failed.map(\.1) + [recording(failed.map(\.0))].compactMap(\.self))
            } catch { return ([], [error]) }
        }

        private func recording(_ entries: [Reservation]) -> Failure? { Failure.failure { () throws(Failure) in try record(entries, false) } }

        private func set(_ id: UInt32, enabled: Bool) throws(Failure) {
            try write(id, enabled)
            try Failure.require(try read(id) == enabled, refused)
        }

        private func revert(_ entry: Reservation) -> (Reservation, Failure)? {
            Failure.failure { () throws(Failure) in
                let set = try read(entry.id) == entry.wasEnabled ? nil : set
                try set?(entry.id, entry.wasEnabled)
            }.map { failure in (entry, failure) }
        }
    }
}
