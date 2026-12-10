public import AppKit
internal import CoreGraphics
internal import IOKit.hidsystem
public import KeyLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct PhysicalShortcut: Hashable, Sendable {
    // --- [CHORD]

    public let keyCodes: Set<UInt16>
    public let modifiers: NSEvent.ModifierFlags

    public init?(keyCodes: Set<UInt16>, modifiers: NSEvent.ModifierFlags) {
        let flags = Self.normalizedModifiers(modifiers)
        guard keyCodes.allSatisfy({ code in !Self.isModifier(code) }),
            !keyCodes.isEmpty || !flags.isEmpty
        else { return nil }
        self.keyCodes = keyCodes
        self.modifiers = flags
    }

    public init(_ systemShortcut: SystemShortcut) {
        self.keyCodes = [UInt16(systemShortcut.keyCode)]
        self.modifiers = NSEvent.ModifierFlags(systemShortcut.modifiers.map(Self.appKitFlag))
    }

    public var systemShortcut: SystemShortcut? {
        guard keyCodes.count == 1, let keyCode = keyCodes.first else { return nil }
        let matched = Set(
            KeyLayout.Modifier.allCases.filter { modifier in
                modifiers.contains(Self.appKitFlag(for: modifier))
            }
        )
        return SystemShortcut(keyCode: CGKeyCode(keyCode), modifiers: matched)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(keyCodes)
        hasher.combine(modifiers.rawValue)
    }

    // --- [MODIFIERS]

    private struct ModifierPair {
        let aggregate: NSEvent.ModifierFlags
        let leftKey: UInt16
        let leftMask: UInt
        let rightKey: UInt16
        let rightMask: UInt
    }

    public static let functionKey = UInt16(KeyLayout.Modifier.function.key.code)
    private static let capsLockKey: UInt16 = 0x39

    private static let modifierPairs: [ModifierPair] = [
        ModifierPair(
            aggregate: .control,
            leftKey: UInt16(KeyLayout.Modifier.control.key.code),
            leftMask: UInt(NX_DEVICELCTLKEYMASK),
            rightKey: 0x3E,
            rightMask: UInt(NX_DEVICERCTLKEYMASK),
        ),
        ModifierPair(
            aggregate: .option,
            leftKey: UInt16(KeyLayout.Modifier.option.key.code),
            leftMask: UInt(NX_DEVICELALTKEYMASK),
            rightKey: 0x3D,
            rightMask: UInt(NX_DEVICERALTKEYMASK),
        ),
        ModifierPair(
            aggregate: .shift,
            leftKey: UInt16(KeyLayout.Modifier.shift.key.code),
            leftMask: UInt(NX_DEVICELSHIFTKEYMASK),
            rightKey: 0x3C,
            rightMask: UInt(NX_DEVICERSHIFTKEYMASK),
        ),
        ModifierPair(
            aggregate: .command,
            leftKey: UInt16(KeyLayout.Modifier.command.key.code),
            leftMask: UInt(NX_DEVICELCMDKEYMASK),
            rightKey: 0x36,
            rightMask: UInt(NX_DEVICERCMDKEYMASK),
        ),
    ]

    public static let aggregateModifiers = NSEvent.ModifierFlags([.function] + modifierPairs.map(\.aggregate))

    private static let sideModifiers = NSEvent.ModifierFlags(
        modifierPairs.flatMap { pair in
            [NSEvent.ModifierFlags(rawValue: pair.leftMask), NSEvent.ModifierFlags(rawValue: pair.rightMask)]
        }
    )

    public static let trackedModifiers: NSEvent.ModifierFlags = aggregateModifiers.union(sideModifiers)

    var matchModifiers: [NSEvent.ModifierFlags] {
        let activeSideMasks = Self.modifierPairs.compactMap { pair -> NSEvent.ModifierFlags? in
            let sides = NSEvent.ModifierFlags(rawValue: pair.leftMask | pair.rightMask)
            return modifiers.isDisjoint(with: sides) ? nil : sides
        }
        return (0..<(1 << activeSideMasks.count)).map { maskBits in
            activeSideMasks.enumerated().reduce(modifiers) { candidate, entry in
                (maskBits & (1 << entry.offset)) != 0 ? candidate.subtracting(entry.element) : candidate
            }
        }
    }

    var specificity: Int {
        Self.modifierPairs.count { pair in
            modifiers.rawValue & (pair.leftMask | pair.rightMask) != 0
        }
    }

    private static func appKitFlag(for modifier: KeyLayout.Modifier) -> NSEvent.ModifierFlags {
        switch modifier {
            case .command: .command
            case .shift: .shift
            case .option: .option
            case .control: .control
            case .function: .function
        }
    }

    private static func isModifier(_ code: UInt16) -> Bool {
        code == functionKey
            || code == capsLockKey
            || modifierPairs.contains { pair in pair.leftKey == code || pair.rightKey == code }
    }

    public static func normalizedModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        let base = flags.intersection(trackedModifiers)
        return modifierPairs.reduce(base) { normalized, pair in
            flags.rawValue & (pair.leftMask | pair.rightMask) != 0 ? normalized.union(pair.aggregate) : normalized
        }
    }

    public static func modifierGain(
        for key: UInt16,
        from previous: NSEvent.ModifierFlags,
        to current: NSEvent.ModifierFlags,
    ) -> NSEvent.ModifierFlags {
        let gained = current.subtracting(previous)
        if key == functionKey { return gained.intersection(.function) }
        guard let pair = modifierPairs.first(where: { entry in entry.leftKey == key || entry.rightKey == key }) else {
            return []
        }
        let sides = NSEvent.ModifierFlags(rawValue: pair.leftMask | pair.rightMask)
        let side = NSEvent.ModifierFlags(rawValue: pair.leftKey == key ? pair.leftMask : pair.rightMask)
        if current.isDisjoint(with: sides) { return gained.intersection(pair.aggregate) }
        return gained.contains(side) ? gained.intersection(side.union(pair.aggregate)) : []
    }
}

public struct PhysicalKeys: Equatable, Sendable {
    // --- [STATE]

    private var pressed: [UInt16: UInt16] = [:]
    private var lastModifiers: NSEvent.ModifierFlags?

    public init(modifiers: NSEvent.ModifierFlags? = nil) {
        lastModifiers = modifiers
    }

    public var isEmpty: Bool { pressed.isEmpty }
    public var keyCodes: Set<UInt16> { Set(pressed.values) }
    public var modifiers: NSEvent.ModifierFlags { lastModifiers ?? [] }

    public static var heldModifiers: NSEvent.ModifierFlags {
        let base = PhysicalShortcut.normalizedModifiers(NSEvent.modifierFlags).subtracting(.function)
        return isFunctionHeld ? base.union(.function) : base
    }

    private static var isFunctionHeld: Bool {
        CGEventSource.keyState(.hidSystemState, key: PhysicalShortcut.functionKey)
    }

    // --- [EVENTS]

    public mutating func updateModifiers(_ event: NSEvent) -> NSEvent.ModifierFlags {
        let isModifierEvent = event.type == .flagsChanged
        let isFunctionEvent = isModifierEvent && event.keyCode == PhysicalShortcut.functionKey
        let previous = lastModifiers ?? (!isFunctionEvent && Self.isFunctionHeld ? .function : [])
        var current = PhysicalShortcut.normalizedModifiers(event.modifierFlags)
        if !isFunctionEvent, !previous.contains(.function) { current.remove(.function) }
        lastModifiers = current
        return isModifierEvent ? PhysicalShortcut.modifierGain(for: event.keyCode, from: previous, to: current) : []
    }

    public mutating func press(_ key: UInt16) -> Bool {
        guard pressed[key] == nil else { return false }
        pressed[key] = modifiers.contains(.function) ? Self.keyBeforeFunctionTranslation(key) : key
        return true
    }

    public func hardwareKey(for key: UInt16) -> UInt16? {
        pressed[key] != nil ? key : pressed.first { entry in entry.value == key }?.key
    }

    public mutating func release(_ hardwareKey: UInt16) {
        pressed.removeValue(forKey: hardwareKey)
    }

    public mutating func releaseAll() {
        pressed.removeAll()
    }

    private static func keyBeforeFunctionTranslation(_ key: UInt16) -> UInt16 {
        switch CGKeyCode(key) {
            case Key.Special.home.codes.key: UInt16(Key.Special.left.codes.key)
            case Key.Special.end.codes.key: UInt16(Key.Special.right.codes.key)
            case Key.Special.pageUp.codes.key: UInt16(Key.Special.up.codes.key)
            case Key.Special.pageDown.codes.key: UInt16(Key.Special.down.codes.key)
            case Key.Special.forwardDelete.codes.key: UInt16(Key.Special.delete.codes.key)
            default: key
        }
    }
}
