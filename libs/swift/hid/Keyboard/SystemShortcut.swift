public import AppKit
internal import Carbon.HIToolbox
internal import CoreFoundation
public import CoreGraphics
internal import Encoding
internal import HIDDevices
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

    private static let supported = CGEventFlags(Set(Modifier.allCases)).union(.maskAlphaShift)

    public let keyCode: CGKeyCode

    private let mask: CGEventFlags.RawValue

    public init(keyCode: CGKeyCode, modifiers: Set<Modifier> = [], capsLock: Bool = false) {
        self.init(keyCode: keyCode, mask: CGEventFlags(modifiers).union(capsLock ? .maskAlphaShift : []).rawValue)
    }

    public init(keyCode: CGKeyCode, flags: CGEventFlags, functionHeld: Bool = false) {
        let synthesized = !functionHeld && Key.Special.byCode[keyCode]?.synthesizesFunctionModifier == true
        self.init(keyCode: keyCode, mask: flags.normalizedModifiers.intersection(Self.supported).subtracting(synthesized ? .maskSecondaryFn : []).rawValue)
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
        try fields.encode(Modifier.allCases.filter(modifiers.contains), forKey: .modifiers)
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
            let enabled = try KeyboardError.require(entry[kHISymbolicHotKeyEnabled] as? NSNumber, or: invalid)
            try KeyboardError.require(CFGetTypeID(enabled) == CFBooleanGetTypeID(), invalid)
            let code: CGKeyCode? = RegistryEntry.integer(entry[kHISymbolicHotKeyCode])
            let modifiers: Int? = RegistryEntry.integer(entry[kHISymbolicHotKeyModifiers])
            return switch (enabled.boolValue, code, modifiers) {
            case (false, _, _): nil
            case (true, let code?, _) where code == Key.unmappedCode: nil
            case (true, let code?, let modifiers?): Self(keyCode: code, flags: CGEventFlags(carbon: modifiers))
            default: throw invalid
            }
        }
        return Set(shortcuts.compactMap(\.self))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEventSource { @MainActor public static var isSecureInputEnabled: Bool { IsSecureEventInputEnabled() } }
