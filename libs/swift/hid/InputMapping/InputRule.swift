public import CoreGraphics
public import Encoding
public import Foundation
public import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum InputStage: String, CaseIterable, Codable, Sendable {
    case substitution
    case rule
    case function
}

public enum InputDisposition: String, CaseIterable, Codable, Sendable {
    case run
    case pass
    case consume
}

public enum InputTarget: String, CaseIterable, Codable, Sendable {
    case focused
    case underPointer
}

public enum InputPhase: String, CaseIterable, Codable, Sendable {
    case pressed
    case released
    case alone
    case held
    case doublePress
    case delayed
    case cancelled
    case followedBy
    case left
    case right
    case up
    case down
    case changed

    var isDirection: Bool {
        switch self {
        case .left, .right, .up, .down: true
        default: false
        }
    }

    var directsMotion: Bool { isDirection || self == .changed }
}

@DefaultedCodable @MemberwiseInit(.public) public struct InputTiming: Hashable, Sendable {
    public var dragDistance: Double
    @Init @Seconds public var stepPause: Duration
    @Init @Seconds public var longPress: Duration
    @Init @Seconds public var tapAlone: Duration
    @Init @Seconds public var chord: Duration
    @Init @Seconds public var doublePress: Duration
    @Init @Seconds public var debounce: Duration
    @Init @Seconds public var sequence: Duration? = nil
    @Init @Seconds public var delay: Duration? = nil
    @Init @Seconds public var repeatDelay: Duration? = nil
    @Init @Seconds public var repeatInterval: Duration? = nil
    public var strokeTolerance: Double? = nil
}

@DefaultedCodable @MemberwiseInit(.public) public struct ChordOptions: Hashable, Sendable {
    public enum Order: String, CaseIterable, Codable, Hashable, Sendable {
        case any
        case forward
        case reverse
    }

    public enum Release: String, CaseIterable, Codable, Hashable, Sendable {
        case first
        case last
    }

    public var pressOrder: Order = .any
    public var releaseOrder: Order = .any
    public var endsOn: Release = .first
    public var allowsInterruption = false
}

public struct InputRule<Action: Codable & Hashable & Sendable>: Identifiable, Codable, Hashable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case id, name, enabled, condition
        case bindings = "rows"
    }

    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var condition: InputCondition
    private var bindings: [JSONDocument<InputBinding<Action>>]

    public init(id: UUID = UUID(), name: String, enabled: Bool = true, condition: InputCondition = .all([]), rows: [InputBinding<Action>] = []) {
        (self.id, self.name, self.enabled, self.condition) = (id, name, enabled, condition)
        bindings = rows.map { JSONDocument($0) }
    }

    public var rows: [InputBinding<Action>] {
        get { bindings.map(\.known) }
        set { bindings = bindings.replacing(with: newValue) }
    }
}

public struct InputBinding<Action: Codable & Hashable & Sendable>: Identifiable, Codable, Hashable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case id, trigger, enabled, stage, condition, disposition, target, requiredFlags, allowedFlags
        case thresholds = "timing"
        case actions = "outputs"
        case chord = "chordOptions"
    }

    public var id: UUID
    public var trigger: InputTrigger
    public var enabled: Bool
    public var stage: InputStage
    public var condition: InputCondition
    public var disposition: InputDisposition
    public var target: InputTarget
    private var thresholds: JSONDocument<InputTiming>?
    private var actions: [JSONDocument<InputOutput<Action>>]
    private var chord: JSONDocument<ChordOptions>?
    private var requiredFlags: UInt64
    private var allowedFlags: UInt64?

    public init(
        id: UUID = UUID(), trigger: InputTrigger, enabled: Bool = true, stage: InputStage = .rule, required: CGEventFlags = [], allowed: CGEventFlags? = [], condition: InputCondition = .all([]),
        disposition: InputDisposition = .run, target: InputTarget = .focused, timing: InputTiming? = nil, outputs: [InputOutput<Action>] = [], chordOptions: ChordOptions? = nil
    ) {
        (self.id, self.trigger, self.enabled, self.stage) = (id, trigger, enabled, stage)
        (requiredFlags, allowedFlags) = (required.rawValue, allowed?.rawValue)
        (self.condition, self.disposition, self.target) = (condition, disposition, target)
        thresholds = timing.map { JSONDocument($0) }
        actions = outputs.map { JSONDocument($0) }
        chord = chordOptions.map { JSONDocument($0) }
    }

    public var required: CGEventFlags {
        get { CGEventFlags(rawValue: requiredFlags) }
        set { requiredFlags = newValue.rawValue }
    }

    public var allowed: CGEventFlags? {
        get { allowedFlags.map(CGEventFlags.init(rawValue:)) }
        set { allowedFlags = newValue?.rawValue }
    }

    public var timing: InputTiming? {
        get { thresholds?.known }
        set { thresholds = newValue.map { JSONDocument($0, keeping: thresholds) } }
    }

    public var outputs: [InputOutput<Action>] {
        get { actions.map(\.known) }
        set { actions = actions.replacing(with: newValue) }
    }

    public var chordOptions: ChordOptions? {
        get { chord?.known }
        set { chord = newValue.map { JSONDocument($0, keeping: chord) } }
    }
}

@MemberwiseInit(.public) public struct InputOutput<Action: Codable & Hashable & Sendable>: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID = UUID()
    public var phase: InputPhase = .pressed
    public var action: Action
    public var modifiers: Set<Modifier> = []
    public var condition: InputCondition = .all([])
    @Init @Seconds public var hold: Duration = .zero
    public var lazy = false
    public var halt = false
    public var repeats = false

    func replacingAction<Other>(with action: Other) -> InputOutput<Other> {
        InputOutput<Other>(id: id, phase: phase, action: action, modifiers: modifiers, condition: condition, hold: hold, lazy: lazy, halt: halt, repeats: repeats)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array {
    fileprivate func replacing<Value: Identifiable>(with values: [Value]) -> Self where Element == JSONDocument<Value> {
        let previous = Dictionary(lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return values.map { JSONDocument($0, keeping: previous[$0.id]) }
    }
}
