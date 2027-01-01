public import CoreHID
internal import Encoding
public import Foundation
public import InputMapping
public import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct KeyboardOptions: Hashable, Sendable {
    public var enabled = true
    public var managesLight = true
    public var swapsISO = false
    public var treatsAsBuiltIn = false
    public var disablesBuiltIn = false
}

@MemberwiseInit(.public) public struct KeyboardInput: Codable, Hashable, Sendable {
    public let id: UUID
    public let profile: UUID?
    public let references: Set<UInt64>
    public let builtIn: Bool
    public let options: KeyboardOptions
}

public enum KeyboardOutput: Codable, Hashable, Sendable {
    case key(page: UInt16, usage: UInt16)
    case modifiers(Set<Modifier>)
    case sticky(Set<Modifier>)
    case light(Bool)
    case variable(String, Int)
    case action

    public var trigger: InputTrigger? {
        switch self {
        case .key(let page, let usage): .key(page: page, usage: usage)
        default: nil
        }
    }

    public var usages: [HIDUsage] {
        switch self {
        case .modifiers(let modifiers), .sticky(let modifiers): Modifier.allCases.filter(modifiers.contains).map(\.usage)
        case .key(let page, let usage): [HIDUsage(page: page, usage: usage)]
        case .action, .light, .variable: []
        }
    }
}

@MemberwiseInit(.public) public struct KeyboardPlan: Codable, Hashable, Sendable {
    public let snapshot: RuleSnapshot<KeyboardOutput>
    public let forwarded: Set<InputTrigger>
    public let outputKeys: Set<InputTrigger>
    public let layout: KeyboardReport.StandardType
    public let keyboards: [KeyboardInput]
    public let allowsSessionInput: Bool
    public let beforeLogin: Bool
    public let cancelWindow: Duration
    public let acquisitionTimeout: Duration
    public let serviceDelays: [Duration]
    public let capacity: Int
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputTrigger {
    public var isKeyboardInput: Bool {
        switch self {
        case .key, .anyKey: true
        case .chord(let members), .sequence(let members): !members.isEmpty && leaves.allSatisfy(\.isKeyboardInput)
        default: false
        }
    }
}
