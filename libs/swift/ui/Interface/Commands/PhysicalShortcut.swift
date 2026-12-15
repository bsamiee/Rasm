internal import Algorithms
public import AppKit
internal import CoreGraphics
public import Keyboard

// --- [MODELS] --------------------------------------------------------------------------

public struct PhysicalShortcut: Hashable, Sendable {
    // --- [CHORD]

    public let keyCodes: Set<UInt16>
    public let modifiers: NSEvent.ModifierFlags

    public init?(keyCodes: Set<UInt16>, modifiers: NSEvent.ModifierFlags) {
        let flags = Self.normalizedModifiers(modifiers)
        switch (keyCodes.first(where: Self.isModifier), keyCodes.isEmpty && flags.isEmpty) {
        case (nil, false):
            self.keyCodes = keyCodes
            self.modifiers = flags
        default: return nil
        }
    }

    public init(_ systemShortcut: SystemShortcut) {
        self.keyCodes = [systemShortcut.keyCode]
        self.modifiers = NSEvent.ModifierFlags(rawValue: UInt(systemShortcut.modifierMask.cgEventFlags.rawValue)).intersection(Self.aggregateModifiers)
    }

    public var systemShortcut: SystemShortcut? {
        switch (keyCodes.count, keyCodes.first) {
        case (1, let keyCode?): return SystemShortcut(keyCode: keyCode, modifierMask: ModifierMask(flags: CGEventFlags(rawValue: UInt64(modifiers.rawValue))))
        default: return nil
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(keyCodes)
        hasher.combine(modifiers.rawValue)
    }

    // --- [MODIFIERS]

    fileprivate static let functionKey = Keyboard::Modifier.function.key.code
    private static let modifierPairs: [(aggregate: NSEvent.ModifierFlags, sides: NSEvent.ModifierFlags)] = Keyboard::Modifier.allCases.compactMap { modifier in
        modifier.rightKey.map { right in
            let left = modifier.key
            let sides = left.flag.union(right.flag).subtracting(left.logicalFlag)
            return (NSEvent.ModifierFlags(rawValue: UInt(left.logicalFlag.rawValue)), NSEvent.ModifierFlags(rawValue: UInt(sides.rawValue)))
        }
    }
    static let aggregateModifiers = NSEvent.ModifierFlags(rawValue: UInt(ModifierMask(modifiers: Keyboard::Modifier.allCases).cgEventFlags.rawValue))
    private static let sideModifiers = Keyboard::Modifier.byCode.values.map { NSEvent.ModifierFlags(rawValue: UInt($0.rawValue)).subtracting(aggregateModifiers) }.filter { !$0.isEmpty }
    private static let trackedModifiers = aggregateModifiers.union(NSEvent.ModifierFlags(sideModifiers))

    var matchModifiers: [NSEvent.ModifierFlags] {
        let active = Self.sideModifiers.filter(modifiers.contains)
        return active.combinations(ofCount: 0...).map { modifiers.subtracting(NSEvent.ModifierFlags($0)) }
    }

    var specificity: Int { modifiers.subtracting(Self.aggregateModifiers).rawValue.nonzeroBitCount }

    private static func isModifier(_ code: UInt16) -> Bool { code == Key.Special.capsLock.codes.key || Keyboard::Modifier.byCode[code] != nil }

    public static func normalizedModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        let base = flags.intersection(trackedModifiers)
        return modifierPairs.reduce(base) { normalized, pair in flags.isDisjoint(with: pair.sides) ? normalized : normalized.union(pair.aggregate) }
    }

    fileprivate static func modifierGain(for key: UInt16, from previous: NSEvent.ModifierFlags, to current: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        let gained = current.subtracting(previous)
        let flags = Keyboard::Modifier.byCode[key].map { NSEvent.ModifierFlags(rawValue: UInt($0.rawValue)) } ?? []
        let aggregate = flags.intersection(aggregateModifiers)
        let sides = modifierPairs.first { $0.aggregate == aggregate }?.sides ?? []
        return current.isDisjoint(with: sides) ? gained.intersection(aggregate) : gained.isDisjoint(with: flags.intersection(sides)) ? [] : gained.intersection(flags)
    }
}

struct PhysicalKeys: Equatable, Sendable {
    // --- [STATE]

    private var pressed: [UInt16: UInt16] = [:]
    private var lastModifiers: NSEvent.ModifierFlags?

    init(modifiers: NSEvent.ModifierFlags? = nil) { lastModifiers = modifiers }

    var isEmpty: Bool { pressed.isEmpty }
    var keyCodes: Set<UInt16> { Set(pressed.values) }
    var modifiers: NSEvent.ModifierFlags { lastModifiers ?? [] }

    static var heldModifiers: NSEvent.ModifierFlags {
        let base = PhysicalShortcut.normalizedModifiers(NSEvent.modifierFlags).subtracting(.function)
        return isFunctionHeld ? base.union(.function) : base
    }

    private static var isFunctionHeld: Bool { CGEventSource.keyState(.hidSystemState, key: PhysicalShortcut.functionKey) }

    // --- [EVENTS]

    mutating func updateModifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        let isModifierEvent = event.type == .flagsChanged
        let isFunctionEvent = isModifierEvent && event.keyCode == PhysicalShortcut.functionKey
        let previous = lastModifiers ?? (!isFunctionEvent && Self.isFunctionHeld ? .function : [])
        let reported = PhysicalShortcut.normalizedModifiers(event.modifierFlags)
        let current = isFunctionEvent || previous.contains(.function) ? reported : reported.subtracting(.function)
        lastModifiers = current
        return isModifierEvent ? PhysicalShortcut.modifierGain(for: event.keyCode, from: previous, to: current) : []
    }

    mutating func press(_ key: UInt16) -> Bool {
        switch pressed[key] {
        case .some: return false
        case nil:
            pressed[key] = modifiers.contains(.function) ? Self.keyBeforeFunctionTranslation(key) : key
            return true
        }
    }

    func hardwareKey(for key: UInt16) -> UInt16? { pressed[key] != nil ? key : pressed.first { entry in entry.value == key }?.key }

    mutating func release(_ hardwareKey: UInt16) { pressed.removeValue(forKey: hardwareKey) }

    mutating func releaseAll() { pressed.removeAll() }

    private static func keyBeforeFunctionTranslation(_ key: UInt16) -> UInt16 {
        switch Key.Special.byCode[key] {
        case .home: Key.Special.left.codes.key
        case .end: Key.Special.right.codes.key
        case .pageUp: Key.Special.up.codes.key
        case .pageDown: Key.Special.down.codes.key
        case .forwardDelete: Key.Special.delete.codes.key
        default: key
        }
    }
}
