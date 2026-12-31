public import AppKit
internal import Carbon.HIToolbox
public import CoreGraphics
public import CoreHID
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

public enum Modifier: String, CaseIterable, Codable, Hashable, Sendable {
    case command
    case shift
    case option
    case control
    case function

    public static let byCode: [CGKeyCode: CGEventFlags] = Dictionary(
        uniqueKeysWithValues: allCases.flatMap { modifier in [modifier.key, modifier.rightKey].compactMap(\.self) }.map { key in (key.code, key.flag) })

    private static let byUsage: [HIDUsage: CGEventFlags] = {
        let families: [Self] = [.control, .shift, .option, .command]
        let flags: [CGEventFlags] = families.map(\.key.flag) + families.compactMap(\.rightKey?.flag)
        let first = HIDUsage.KeyboardOrKeypadUsage.keyboardLeftControl.rawValue
        let sided = flags.enumerated().map { index, flag in (HIDUsage(page: HIDUsage.KeyboardOrKeypadUsage.page, usage: first + UInt16(index)), flag) }
        return Dictionary(uniqueKeysWithValues: sided + [(HIDUsage(page: 0xFF, usage: 3), function.key.flag)])
    }()

    public var flag: CGEventFlags { row.flag }
    public var symbol: String { row.symbol }
    public var key: (code: CGKeyCode, flag: CGEventFlags) { sided(row.left.code, row.left.device) }
    public var rightKey: (code: CGKeyCode, flag: CGEventFlags)? { row.right.map { right in sided(right.code, right.device) } }

    package var sides: CGEventFlags { key.flag.union(rightKey?.flag ?? []).subtracting(flag) }
    fileprivate var carbon: (written: Int, read: Int) { (row.left.carbon, row.left.carbon | (row.right?.carbon ?? 0)) }

    private var row: (flag: CGEventFlags, symbol: String, left: (code: Int, device: Int32, carbon: Int), right: (code: Int, device: Int32, carbon: Int)?) {
        switch self {
        case .command: (.maskCommand, "⌘", (kVK_Command, NX_DEVICELCMDKEYMASK, cmdKey), (kVK_RightCommand, NX_DEVICERCMDKEYMASK, cmdKey))
        case .shift: (.maskShift, "⇧", (kVK_Shift, NX_DEVICELSHIFTKEYMASK, shiftKey), (kVK_RightShift, NX_DEVICERSHIFTKEYMASK, rightShiftKey))
        case .option: (.maskAlternate, "⌥", (kVK_Option, NX_DEVICELALTKEYMASK, optionKey), (kVK_RightOption, NX_DEVICERALTKEYMASK, rightOptionKey))
        case .control: (.maskControl, "⌃", (kVK_Control, NX_DEVICELCTLKEYMASK, controlKey), (kVK_RightControl, NX_DEVICERCTLKEYMASK, rightControlKey))
        case .function: (.maskSecondaryFn, "fn", (kVK_Function, NX_SECONDARYFNMASK, kEventKeyModifierFnMask), nil)
        }
    }

    public static func flags(for usage: HIDUsage) -> CGEventFlags? { byUsage[usage.canonical] }

    private func sided(_ code: Int, _ device: Int32) -> (code: CGKeyCode, flag: CGEventFlags) { (CGKeyCode(code), flag.union(CGEventFlags(rawValue: UInt64(device)))) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<Modifier> { public var symbols: String { [.control, .option, .shift, .command, .function].filter(contains).map(\.symbol).joined() } }

extension HIDUsage { var canonical: Self { Self(page: page, usage: usage) } }

extension CGEventFlags {
    private static let families = Modifier.allCases.map { modifier in (modifier.flag, modifier.sides) } + [(.maskAlphaShift, [])]

    public init(_ modifiers: Set<Modifier>) { self.init(modifiers.map(\.flag)) }
    public init(_ flags: NSEvent.ModifierFlags) { self.init(rawValue: UInt64(flags.rawValue)) }

    init(carbon: Int) { self = Self(Set(Modifier.allCases.filter { modifier in carbon & modifier.carbon.read != 0 })).union(carbon & alphaLock == 0 ? [] : .maskAlphaShift) }

    public var modifiers: Set<Modifier> {
        let held = normalizedModifiers
        return Set(Modifier.allCases.filter { modifier in held.contains(modifier.flag) })
    }

    var carbon: UInt32 { UInt32(Modifier.allCases.reduce(contains(.maskAlphaShift) ? alphaLock : 0) { bits, modifier in contains(modifier.flag) ? bits | modifier.carbon.written : bits }) }
    var layoutState: UInt32 { carbon >> 8 & 0xFF }
    var normalizedModifiers: Self { Self.families.reduce(self) { flags, family in flags.isDisjoint(with: family.1) ? flags : flags.union(family.0) } }

    public func isDisjoint(with modifiers: Set<Modifier>) -> Bool { normalizedModifiers.isDisjoint(with: Self(modifiers)) }

    public func match(required: Self, allowing extras: Self?) -> (matched: Self, remaining: Self, requiredCount: Int)? {
        let empty: (matched: Self, remaining: Self, requiredCount: Int)? = ([], [], 0)
        return Self.families.reduce(empty) { match, group in
            match.flatMap { current in
                let (family, sides) = group
                let held = intersection(isDisjoint(with: sides) ? family : sides)
                let asked = required.intersection(required.isDisjoint(with: sides) ? family : sides)
                let taken = asked == family ? held : asked
                let left = held.subtracting(taken)
                let allowed =
                    extras.map { extras in
                        let permitted = extras.intersection(sides)
                        return permitted.isEmpty ? left.isEmpty || extras.contains(family) : left.isSubset(of: permitted)
                    } ?? true
                let fits = allowed && taken.isSubset(of: held) && taken.isEmpty == asked.isEmpty
                let matched = taken.isEmpty ? current.matched : current.matched.union(taken).union(family)
                let remaining = left.isEmpty ? current.remaining : current.remaining.union(left).union(family)
                return fits ? (matched, remaining, current.requiredCount + asked.rawValue.nonzeroBitCount) : nil
            }
        }
    }
}

extension NSEvent.ModifierFlags { public init(_ flags: CGEventFlags) { self.init(rawValue: UInt(flags.rawValue)) } }
