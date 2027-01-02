public import AppKit
internal import Carbon.HIToolbox
public import CoreGraphics
public import CoreHID
internal import HIDDevices
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

public enum Modifier: String, CaseIterable, Codable, Hashable, Sendable {
    case command
    case shift
    case option
    case control
    case function

    public enum Side: String, CaseIterable, Codable, Sendable {
        case any
        case left
        case right
    }

    public func flags(on side: Side) -> CGEventFlags? {
        switch side {
        case .any: flag
        case .left: rightKey == nil ? nil : key.flag
        case .right: rightKey?.flag
        }
    }

    private struct Switch: Sendable {
        let code: CGKeyCode
        let device: CGEventFlags
        let carbon: Int
        let usage: HIDUsage

        init(_ code: Int, _ device: Int32, _ carbon: Int, _ usage: HIDUsage) {
            self.code = CGKeyCode(code)
            self.device = CGEventFlags(rawValue: UInt64(device))
            self.carbon = carbon
            self.usage = usage
        }

        func key(_ flag: CGEventFlags) -> (code: CGKeyCode, flag: CGEventFlags) { (code, flag.union(device)) }
    }

    private static let byUsage: [HIDUsage: (code: CGKeyCode, flag: CGEventFlags)] = Dictionary(
        uniqueKeysWithValues: allCases.lazy.flatMap { modifier in
            let (flag, _, left, right) = modifier.row
            return [left, right].lazy.compactMap { side in side.map { ($0.usage, $0.key(flag)) } }
        })

    public init?(usage: HIDUsage) {
        switch Self.flags(for: usage).flatMap({ flags in Self.allCases.first { flags.contains($0.flag) } }) {
        case let value?: self = value
        case nil: return nil
        }
    }

    public static let byCode = Dictionary(uniqueKeysWithValues: byUsage.values.lazy.map { ($0.code, $0.flag) })

    public var flag: CGEventFlags { row.flag }
    public var symbol: String { row.symbol }
    public var key: (code: CGKeyCode, flag: CGEventFlags) { row.left.key(flag) }
    public var rightKey: (code: CGKeyCode, flag: CGEventFlags)? { row.right?.key(flag) }
    public var usage: HIDUsage { row.left.usage }
    public var rightUsage: HIDUsage? { row.right?.usage }

    package var sides: CGEventFlags { row.right.map { row.left.device.union($0.device) } ?? [] }
    fileprivate var carbon: (written: Int, read: Int) { (row.left.carbon, row.left.carbon | (row.right?.carbon ?? 0)) }

    private var row: (flag: CGEventFlags, symbol: String, left: Switch, right: Switch?) {
        switch self {
        case .command:
            (
                .maskCommand, "⌘", Switch(kVK_Command, NX_DEVICELCMDKEYMASK, cmdKey, .keyboardOrKeypad(.keyboardLeftGUI)),
                Switch(kVK_RightCommand, NX_DEVICERCMDKEYMASK, cmdKey, .keyboardOrKeypad(.keyboardRightGUI))
            )
        case .shift:
            (
                .maskShift, "⇧", Switch(kVK_Shift, NX_DEVICELSHIFTKEYMASK, shiftKey, .keyboardOrKeypad(.keyboardLeftShift)),
                Switch(kVK_RightShift, NX_DEVICERSHIFTKEYMASK, rightShiftKey, .keyboardOrKeypad(.keyboardRightShift))
            )
        case .option:
            (
                .maskAlternate, "⌥", Switch(kVK_Option, NX_DEVICELALTKEYMASK, optionKey, .keyboardOrKeypad(.keyboardLeftAlt)),
                Switch(kVK_RightOption, NX_DEVICERALTKEYMASK, rightOptionKey, .keyboardOrKeypad(.keyboardRightAlt))
            )
        case .control:
            (
                .maskControl, "⌃", Switch(kVK_Control, NX_DEVICELCTLKEYMASK, controlKey, .keyboardOrKeypad(.keyboardLeftControl)),
                Switch(kVK_RightControl, NX_DEVICERCTLKEYMASK, rightControlKey, .keyboardOrKeypad(.keyboardRightControl))
            )
        case .function: (.maskSecondaryFn, "fn", Switch(kVK_Function, NX_SECONDARYFNMASK, kEventKeyModifierFnMask, .generic(0xFF, 3)), nil)
        }
    }

    public static func flags(for usage: HIDUsage) -> CGEventFlags? {
        switch usage.canonical {
        case .genericDesktop(.systemFunctionShift), .generic(0xFF01, 3): function.flag
        case let key: byUsage[key]?.flag
        }
    }
}

public enum StickyChange: String, CaseIterable, Codable, Sendable {
    case on
    case off
    case toggle
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<Modifier> { public var symbols: String { [.control, .option, .shift, .command, .function].lazy.filter(contains).map(\.symbol).joined() } }

extension CGEventFlags {
    private static let families = Modifier.allCases.map { modifier in (flag: modifier.flag, sides: modifier.sides, carbon: modifier.carbon) }
    static let aggregateModifiers = Self(families.lazy.map(\.flag))
    static let sideModifiers = Self(families.lazy.map(\.sides))
    static let shortcutModifiers = aggregateModifiers.union(.maskAlphaShift)

    public init(_ modifiers: Set<Modifier>) { self.init(modifiers.lazy.map(\.flag)) }
    public init(_ flags: NSEvent.ModifierFlags) { self.init(rawValue: UInt64(flags.rawValue)) }

    init(carbon: Int) { self = Self.families.reduce(carbon & alphaLock == 0 ? Self() : .maskAlphaShift) { flags, modifier in carbon & modifier.carbon.read == 0 ? flags : flags.union(modifier.flag) } }

    public var modifiers: Set<Modifier> {
        let held = normalizedModifiers
        return Set(Modifier.allCases.lazy.filter { modifier in held.contains(modifier.flag) })
    }

    var carbon: UInt32 { UInt32(Self.families.reduce(contains(.maskAlphaShift) ? alphaLock : 0) { bits, modifier in contains(modifier.flag) ? bits | modifier.carbon.written : bits }) }
    var layoutState: UInt32 { carbon >> 8 & 0xFF }
    var modifierSides: Self { Self.families.first { contains($0.flag) }?.sides ?? [] }
    var normalizedModifiers: Self {
        isDisjoint(with: Self.sideModifiers) ? self : Self.families.reduce(self) { flags, family in flags.isDisjoint(with: family.sides) ? flags : flags.union(family.flag) }
    }

    public var usages: [HIDUsage] {
        let held = normalizedModifiers
        return Modifier.allCases.filter { held.contains($0.flag) }.flatMap { modifier -> [HIDUsage] in
            let sided = [modifier.usage, modifier.rightUsage].compactMap(\.self).filter { usage in Modifier.flags(for: usage).map { !held.intersection(modifier.sides).isDisjoint(with: $0) } == true }
            return sided.isEmpty ? [modifier.usage] : sided
        }
    }

    public func removing(_ modifiers: Self) -> Self {
        Self.families.reduce(subtracting(modifiers.intersection(.maskAlphaShift))) { flags, family in
            let kept = flags.intersection(family.sides).subtracting(modifiers)
            let rest = flags.subtracting(family.sides.union(family.flag))
            return modifiers.contains(family.flag) ? rest.union(kept.isEmpty ? [] : kept.union(family.flag)) : flags
        }
    }

    public func isDisjoint(with modifiers: Set<Modifier>) -> Bool { normalizedModifiers.isDisjoint(with: Self(modifiers)) }

    private var bindings: (physical: Self, permitted: Self) {
        let lock = intersection(.maskAlphaShift)
        return Self.families.reduce((lock, lock)) { result, family in
            let held = intersection(family.sides)
            let neutral = held.isEmpty && contains(family.flag)
            return (result.0.union(neutral ? family.flag : held), result.1.union(neutral ? family.flag.union(family.sides) : held))
        }
    }

    public func match(required: Self, allowing extras: Self?) -> (matched: Self, remaining: Self, requiredCount: Int)? {
        let held = isDisjoint(with: Self.sideModifiers) ? intersection(.shortcutModifiers) : bindings.physical
        let asked = required.bindings
        let matched = held.intersection(asked.permitted).normalizedModifiers
        let remaining = held.subtracting(matched)
        let fits = asked.physical.isSubset(of: matched) && (remaining.isEmpty || extras.map { remaining.isSubset(of: $0.bindings.permitted) } ?? true)
        return fits ? (matched, remaining.normalizedModifiers, asked.physical.rawValue.nonzeroBitCount) : nil
    }
}

extension NSEvent.ModifierFlags { public init(_ flags: CGEventFlags) { self.init(rawValue: UInt(flags.rawValue)) } }
