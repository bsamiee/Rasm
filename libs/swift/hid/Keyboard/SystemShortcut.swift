public import AppKit
internal import Carbon.HIToolbox
public import CoreGraphics
public import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SystemShortcut: Codable, Hashable, Sendable {
    public var keyCode: CGKeyCode
    public var modifiers: Set<Modifier> = []
    public var capsLock: Bool = false

    public init(keyCode: CGKeyCode, flags: CGEventFlags, functionHeld: Bool = false) {
        let synthesized = !functionHeld && Key.Special.byCode[keyCode]?.synthesizesFunctionModifier == true
        self.init(keyCode: keyCode, modifiers: flags.subtracting(synthesized ? .maskSecondaryFn : []).modifiers, capsLock: flags.contains(.maskAlphaShift))
    }

    public init?(event: CGEvent, functionHeld: Bool = false) {
        switch [.keyDown, .keyUp].contains(event.type) ? CGKeyCode(exactly: event.getIntegerValueField(.keyboardEventKeycode)) : nil {
        case let code? where code != Key.unmappedCode: self.init(keyCode: code, flags: event.flags, functionHeld: functionHeld)
        default: return nil
        }
    }

    public init?(event: NSEvent, functionHeld: Bool = false) {
        switch event.type {
        case .keyDown, .keyUp: self.init(keyCode: event.keyCode, flags: CGEventFlags(event.modifierFlags), functionHeld: functionHeld)
        default: return nil
        }
    }

    @MainActor public static var reserved: Set<Self> {
        get throws(KeyboardError) {
            let listed = try unsafe KeyboardError.checking(as: KeyboardError.symbolicHotKeys) { (listed: inout Unmanaged<CFArray>?) -> OSStatus in unsafe CopySymbolicHotKeys(&listed) }
            let entries = unsafe listed.takeRetainedValue() as? [[String: Any]] ?? []
            return Set(
                entries.compactMap { entry in
                    switch (entry[kHISymbolicHotKeyEnabled] as? Bool, entry[kHISymbolicHotKeyCode] as? CGKeyCode, entry[kHISymbolicHotKeyModifiers] as? Int) {
                    case (true?, let code?, let modifiers?): Self(keyCode: code, flags: CGEventFlags(carbon: modifiers))
                    default: nil
                    }
                })
        }
    }

    public var flags: CGEventFlags { CGEventFlags(modifiers).union(capsLock ? .maskAlphaShift : []) }

    public var chord: KeyChord { KeyChord(Key.Special.byCode[keyCode].map(Key.special) ?? .code(keyCode), modifiers) }

    var ignoringCapsLock: Self { Self(keyCode: keyCode, modifiers: modifiers) }

    public func matches(_ event: Self) -> Bool { [event, event.ignoringCapsLock].contains(self) }
}

// --- [DECODING] ------------------------------------------------------------------------

extension KeyedDecodingContainer { fileprivate func decode(_: Bool.Type, forKey key: Key) throws(any Error) -> Bool { try decodeIfPresent(Bool.self, forKey: key) ?? false } }
