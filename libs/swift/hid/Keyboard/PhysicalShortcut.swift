public import AppKit
internal import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public struct PhysicalShortcut: Hashable, Sendable {
    package static let aggregateModifiers = NSEvent.ModifierFlags(CGEventFlags.aggregateModifiers)

    private static let trackedModifiers = NSEvent.ModifierFlags(CGEventFlags.shortcutModifiers.union(.sideModifiers))

    public let keyCodes: Set<UInt16>
    public let modifiers: NSEvent.ModifierFlags

    public init?(keyCodes: Set<UInt16>, modifiers: NSEvent.ModifierFlags) {
        let flags = Self.normalizedModifiers(modifiers)
        switch keyCodes.first(where: { $0 == Key.unmappedCode || Self.modifier(for: $0) != nil }) {
        case nil where !keyCodes.isEmpty || !flags.isSubset(of: .capsLock):
            self.keyCodes = keyCodes
            self.modifiers = flags
        default: return nil
        }
    }

    public init?(_ shortcut: SystemShortcut) { self.init(keyCodes: [shortcut.keyCode], modifiers: NSEvent.ModifierFlags(shortcut.flags)) }

    public var systemShortcut: SystemShortcut? {
        switch (keyCodes.count, keyCodes.first) {
        case (1, let code?) where specificity == 0: SystemShortcut(keyCode: code, flags: CGEventFlags(modifiers), functionHeld: true)
        default: nil
        }
    }

    package var matchModifiers: some Sequence<NSEvent.ModifierFlags> {
        let fixed = modifiers.intersection(Self.aggregateModifiers)
        let optional = modifiers.subtracting(fixed).rawValue
        return sequence(first: optional) { bits in bits == 0 ? nil : (bits - 1) & optional }.lazy.map { bits in fixed.union(NSEvent.ModifierFlags(rawValue: bits)) }
    }

    package var specificity: Int { CGEventFlags(modifiers).intersection(.sideModifiers).rawValue.nonzeroBitCount }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(keyCodes)
        hasher.combine(modifiers.rawValue)
    }

    public static func normalizedModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags { NSEvent.ModifierFlags(CGEventFlags(flags).normalizedModifiers).intersection(trackedModifiers) }

    fileprivate static func modifier(for code: UInt16) -> NSEvent.ModifierFlags? {
        switch Key.Special.byCode[code] {
        case .capsLock: .capsLock
        case .globe: .function
        default: Modifier.byCode[code].map { NSEvent.ModifierFlags($0) }
        }
    }
}

package struct PhysicalKeys: Equatable, Sendable {
    private var pressed: [(reported: UInt16, underlying: UInt16)] = []
    private var lastModifiers: NSEvent.ModifierFlags?

    package init(modifiers: NSEvent.ModifierFlags? = nil) { lastModifiers = modifiers.map(PhysicalShortcut.normalizedModifiers) }

    package static var heldModifiers: NSEvent.ModifierFlags {
        let flags = PhysicalShortcut.normalizedModifiers(NSEvent.modifierFlags).subtracting(.function)
        return CGEventSource.keyState(.hidSystemState, key: Modifier.function.key.code) ? flags.union(.function) : flags
    }

    package var keyCodes: Set<UInt16> { Set(pressed.lazy.map(\.underlying)) }
    package var modifiers: NSEvent.ModifierFlags { lastModifiers ?? [] }
    package var shortcut: PhysicalShortcut? { PhysicalShortcut(keyCodes: keyCodes, modifiers: modifiers) }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.lastModifiers == rhs.lastModifiers && lhs.pressed.elementsEqual(rhs.pressed, by: ==) }

    @discardableResult package mutating func updateModifiers(keyCode: UInt16, flags: NSEvent.ModifierFlags, isFlagsChanged: Bool) -> NSEvent.ModifierFlags {
        let previous = modifiers
        let changed = isFlagsChanged ? PhysicalShortcut.modifier(for: keyCode) ?? [] : []
        let reported = PhysicalShortcut.normalizedModifiers(flags)
        let current = changed == .function ? reported : reported.subtracting(.function).union(previous.intersection(.function))
        lastModifiers = current
        let gained = current.subtracting(previous).intersection(changed)
        switch gained {
        case []: return []
        default:
            let sides = NSEvent.ModifierFlags(CGEventFlags(changed).modifierSides)
            return current.isDisjoint(with: sides) || !gained.isDisjoint(with: sides) ? gained : []
        }
    }

    @discardableResult package mutating func press(_ key: UInt16) -> Bool {
        let underlying = Self.underlyingKey(for: key, functionHeld: modifiers.contains(.function))
        switch key {
        case Key.unmappedCode: return false
        case _ where PhysicalShortcut.modifier(for: key) != nil || pressed.contains(where: { $0.reported == key || $0.underlying == underlying }): return false
        default:
            pressed.append((key, underlying))
            return true
        }
    }

    package func hardwareKey(for key: UInt16) -> UInt16? { pressedIndex(for: key).map { pressed[$0].reported } }

    @discardableResult package mutating func release(_ key: UInt16) -> UInt16? { pressedIndex(for: key).map { pressed.remove(at: $0).reported } }

    private func pressedIndex(for key: UInt16) -> Int? {
        switch pressed.firstIndex(where: { $0.reported == key }) ?? pressed.firstIndex(where: { $0.underlying == key }) {
        case let index?: return index
        case nil:
            let translated = Self.underlyingKey(for: key, functionHeld: modifiers.contains(.function))
            return translated == key ? nil : pressed.firstIndex { $0.underlying == translated }
        }
    }

    static func underlyingKey(for key: UInt16, functionHeld: Bool) -> UInt16 {
        switch functionHeld ? Key.Special.byCode[key] : nil {
        case .home: Key.Special.left.codes.key
        case .end: Key.Special.right.codes.key
        case .pageUp: Key.Special.up.codes.key
        case .pageDown: Key.Special.down.codes.key
        case .forwardDelete: Key.Special.delete.codes.key
        default: key
        }
    }

    package mutating func releaseAll() {
        pressed.removeAll(keepingCapacity: true)
        lastModifiers = nil
    }
}
