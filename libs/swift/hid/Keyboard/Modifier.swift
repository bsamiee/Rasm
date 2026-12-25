public import AppKit
internal import Carbon.HIToolbox
public import CoreGraphics
internal import IOKit.hidsystem
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum Modifier: String, CaseIterable, Codable, Hashable, Sendable {
    case command
    case shift
    case option
    case control
    case function

    public static let byCode: [CGKeyCode: CGEventFlags] = Dictionary(
        uniqueKeysWithValues: allCases.flatMap { modifier in [modifier.key, modifier.rightKey].compactMap(\.self) }.map { key in (key.code, key.flag) })

    private var row: (flag: CGEventFlags, event: SwiftUI::EventModifiers, symbol: String, left: (code: Int, device: Int32, carbon: Int), right: (code: Int, device: Int32, carbon: Int)?) {
        switch self {
        case .command: (.maskCommand, .command, "⌘", (kVK_Command, NX_DEVICELCMDKEYMASK, cmdKey), (kVK_RightCommand, NX_DEVICERCMDKEYMASK, cmdKey))
        case .shift: (.maskShift, .shift, "⇧", (kVK_Shift, NX_DEVICELSHIFTKEYMASK, shiftKey), (kVK_RightShift, NX_DEVICERSHIFTKEYMASK, rightShiftKey))
        case .option: (.maskAlternate, .option, "⌥", (kVK_Option, NX_DEVICELALTKEYMASK, optionKey), (kVK_RightOption, NX_DEVICERALTKEYMASK, rightOptionKey))
        case .control: (.maskControl, .control, "⌃", (kVK_Control, NX_DEVICELCTLKEYMASK, controlKey), (kVK_RightControl, NX_DEVICERCTLKEYMASK, rightControlKey))
        case .function: (.maskSecondaryFn, [], "fn", (kVK_Function, NX_SECONDARYFNMASK, kEventKeyModifierFnMask), nil)
        }
    }

    public var flag: CGEventFlags { row.flag }

    public var symbol: String { row.symbol }

    public var key: (code: CGKeyCode, flag: CGEventFlags) { sided(row.left.code, row.left.device) }

    public var rightKey: (code: CGKeyCode, flag: CGEventFlags)? { row.right.map { right in sided(right.code, right.device) } }

    fileprivate var event: SwiftUI::EventModifiers { row.event }

    fileprivate var carbon: (written: Int, read: Int) { (row.left.carbon, row.left.carbon | (row.right?.carbon ?? 0)) }

    private func sided(_ code: Int, _ device: Int32) -> (code: CGKeyCode, flag: CGEventFlags) { (CGKeyCode(code), flag.union(CGEventFlags(rawValue: UInt64(device)))) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<Modifier> { public var symbols: String { [.control, .option, .shift, .command, .function].filter(contains).map(\.symbol).joined() } }

extension KeyedEncodingContainer {
    public mutating func encode(_ modifiers: Set<Modifier>, forKey key: Key) throws(any Error) { try encode(Modifier.allCases.filter(modifiers.contains), forKey: key) }
}

extension CGEventFlags {
    public init(_ modifiers: Set<Modifier>) { self.init(modifiers.map(\.flag)) }

    public init(_ flags: NSEvent.ModifierFlags) { self.init(rawValue: UInt64(flags.rawValue)) }

    init(carbon: Int) { self = Self(Set(Modifier.allCases.filter { modifier in carbon & modifier.carbon.read != 0 })).union(carbon & alphaLock == 0 ? [] : .maskAlphaShift) }

    public var modifiers: Set<Modifier> { Set(Modifier.allCases.filter { modifier in contains(modifier.flag) }) }

    public func isDisjoint(with modifiers: Set<Modifier>) -> Bool { !modifiers.contains { modifier in contains(modifier.flag) } }

    var carbon: UInt32 { UInt32(Modifier.allCases.reduce(contains(.maskAlphaShift) ? alphaLock : 0) { bits, modifier in contains(modifier.flag) ? bits | modifier.carbon.written : bits }) }

    var layoutState: UInt32 { carbon >> 8 & 0xFF }
}

extension NSEvent.ModifierFlags { public init(_ flags: CGEventFlags) { self.init(rawValue: UInt(flags.rawValue)) } }

extension SwiftUI::EventModifiers {
    public init(_ modifiers: Set<Modifier>) { self.init(modifiers.map(\.event)) }

    public var modifiers: Set<Modifier> { Set(Modifier.allCases.filter { modifier in !isDisjoint(with: modifier.event) }) }
}
