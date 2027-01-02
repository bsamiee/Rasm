internal import Algorithms
public import CoreGraphics
public import Encoding
public import Foundation
public import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum MappingStage: String, CaseIterable, Codable, Sendable {
    case simpleModifications
    case complexModifications
    case functionKeys
}

public enum BindingDisposition: String, CaseIterable, Codable, Sendable {
    case run
    case pass
    case consume
}

public enum ActionTarget: String, CaseIterable, Codable, Sendable {
    case focused
    case underPointer
}

public enum BindingPhase: String, CaseIterable, Codable, Sendable {
    case pressed
    case released
    case alone
    case held
    case doublePress
    case delayed
    case cancelled
    case followedBy
    case otherKey
    case allReleased
    case left
    case right
    case up
    case down
    case changed

    public var allowsLazy: Bool { self == .pressed }

    public var allowsRepeat: Bool {
        switch self {
        case .pressed, .held, .doublePress, .otherKey: true
        case .released, .alone, .delayed, .cancelled, .followedBy, .allReleased, .left, .right, .up, .down, .changed: false
        }
    }

    var isDirection: Bool {
        switch self {
        case .left, .right, .up, .down: true
        case .pressed, .released, .alone, .held, .doublePress, .delayed, .cancelled, .followedBy, .otherKey, .allReleased, .changed: false
        }
    }

    public var directsMotion: Bool { isDirection || self == .changed }
}

@DefaultedCodable @MemberwiseInit(.public) public struct BindingTiming: Hashable, Sendable {
    public var dragDistance: Double = 20
    @Init @Seconds public var stepPause: Duration = .milliseconds(100)
    @Init @Seconds public var longPress: Duration = .milliseconds(500)
    @Init @Seconds public var tapAlone: Duration = .seconds(1)
    @Init @Seconds public var chord: Duration = .milliseconds(50)
    @Init @Seconds public var doublePress: Duration = .milliseconds(300)
    @Init @Seconds public var debounce: Duration = .zero
    @Init @Seconds public var sequence: Duration? = nil
    @Init @Seconds public var delay: Duration = .milliseconds(500)
    @Init @Seconds public var repeatDelay: Duration? = nil
    @Init @Seconds public var repeatInterval: Duration? = nil
    public var strokeTolerance: Double? = nil
    public var wheelDistance: Double = 1
    @Init @Seconds public var sampling: Duration? = nil

    public enum Threshold: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
        case dragDistance
        case wheelDistance
        case stepPause
        case sampling
        case longPress
        case tapAlone
        case chord
        case doublePress
        case debounce
        case delay
        case sequence
        case repeatDelay
        case repeatInterval
        case strokeTolerance

        public enum Unit: Hashable, Sendable {
            case points
            case milliseconds
        }

        fileprivate struct Definition {
            let unit: Unit
            let inherits: Threshold?
            let read: (BindingTiming) -> Double?
            let write: (inout BindingTiming, Double) -> Void

            init<Storage: ThresholdStorage>(_ path: WritableKeyPath<BindingTiming, Storage>, inheriting source: Threshold? = nil) {
                (unit, inherits) = (Storage.unit, source)
                read = { timing in timing[keyPath: path].measure }
                write = { timing, measure in timing[keyPath: path] = Storage(measure: measure) }
            }
        }

        fileprivate var definition: Definition {
            switch self {
            case .dragDistance: .init(\.dragDistance)
            case .wheelDistance: .init(\.wheelDistance)
            case .stepPause: .init(\.stepPause)
            case .sampling: .init(\.sampling)
            case .longPress: .init(\.longPress)
            case .tapAlone: .init(\.tapAlone)
            case .chord: .init(\.chord)
            case .doublePress: .init(\.doublePress)
            case .debounce: .init(\.debounce)
            case .delay: .init(\.delay)
            case .sequence: .init(\.sequence, inheriting: .doublePress)
            case .repeatDelay: .init(\.repeatDelay, inheriting: .repeatInterval)
            case .repeatInterval: .init(\.repeatInterval)
            case .strokeTolerance: .init(\.strokeTolerance, inheriting: .dragDistance)
            }
        }

        public var unit: Unit { definition.unit }
    }

    public struct Overrides: Codable, Hashable, Sendable {
        fileprivate var values: [Threshold: Double] = [:]

        public init() {}
        public init(from decoder: any Decoder) throws(any Error) { values = try decoder.singleValueContainer().decode([Threshold: Double].self) }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var container = encoder.singleValueContainer()
            try container.encode(values)
        }

        public var isEmpty: Bool { values.isEmpty }

        public subscript(threshold: Threshold) -> Double? {
            get { values[threshold] }
            set { values[threshold] = newValue.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
        }
    }

    public subscript(threshold threshold: Threshold) -> Double {
        get {
            let definition = threshold.definition
            return definition.read(self) ?? definition.inherits.map { self[threshold: $0] } ?? 0
        }
        set { threshold.definition.write(&self, newValue.isFinite ? max(newValue, 0) : self[threshold: threshold]) }
    }

    public func applying(_ overrides: Overrides) -> Self { overrides.values.reduce(into: self) { timing, entry in entry.key.definition.write(&timing, entry.value) } }

    public func overriding(_ shared: Self, keeping prior: Overrides = .init()) -> Overrides {
        Threshold.allCases.reduce(into: Overrides()) { overrides, threshold in
            let stated = threshold.definition.read(self)
            overrides[threshold] = prior[threshold] != nil || stated != threshold.definition.read(shared) ? stated : nil
        }
    }
}

private protocol ThresholdStorage {
    static var unit: BindingTiming.Threshold.Unit { get }
    init(measure: Double)
    var measure: Double? { get }
}

extension Double: ThresholdStorage {
    fileprivate static var unit: BindingTiming.Threshold.Unit { .points }
    fileprivate init(measure: Double) { self = measure }
    fileprivate var measure: Double? { self }
}

extension Duration: ThresholdStorage {
    fileprivate static var unit: BindingTiming.Threshold.Unit { .milliseconds }
    fileprivate init(measure: Double) { self = .milliseconds(measure) }
    fileprivate var measure: Double? { self / .milliseconds(1) }
}

extension Optional: ThresholdStorage where Wrapped: ThresholdStorage {
    fileprivate static var unit: BindingTiming.Threshold.Unit { Wrapped.unit }
    fileprivate init(measure: Double) { self = .some(Wrapped(measure: measure)) }
    fileprivate var measure: Double? { flatMap(\.measure) }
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

public struct EventPattern: Codable, Hashable, Sendable {
    public var trigger: Trigger
    public var integerValue: Int?
    public var mandatoryAny: Bool
    private var requiredFlags: UInt64
    private var allowedFlags: UInt64?

    public init(trigger: Trigger, integerValue: Int? = nil, mandatoryAny: Bool = false, required: CGEventFlags = [], allowed: CGEventFlags? = []) {
        (self.trigger, self.integerValue, self.mandatoryAny) = (trigger, integerValue, mandatoryAny)
        (requiredFlags, allowedFlags) = (required.rawValue, allowed?.rawValue)
    }

    public var required: CGEventFlags { CGEventFlags(rawValue: requiredFlags) }
    public var allowed: CGEventFlags? { allowedFlags.map(CGEventFlags.init(rawValue:)) }

    func match(_ flags: CGEventFlags) -> (matched: CGEventFlags, remaining: CGEventFlags, requiredCount: Int)? { flags.match(required: mandatoryAny ? flags : required, allowing: allowed) }

    public func matches(_ event: PhysicalEvent) -> Bool { trigger.matches(event.trigger) && (integerValue ?? event.integerValue) == event.integerValue && match(event.modifiers) != nil }
}

public enum ActionProjection: Sendable {
    case event(Trigger, flags: CGEventFlags = [])
    case input
    case assignment(VariableAssignment)
    case effect
}

public struct MappingRule<Action: Codable & Hashable & Sendable>: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var notes: String?
    public var enabled: Bool
    public var condition: RuleCondition
    @KeepingUnknown public var bindings: [TriggerBinding<Action>]

    public init(id: UUID = UUID(), name: String = "", notes: String? = nil, enabled: Bool = true, condition: RuleCondition = .always, bindings: [TriggerBinding<Action>] = []) {
        (self.id, self.name, self.enabled, self.condition) = (id, name, enabled, condition)
        self.notes = notes
        self.bindings = bindings
    }

    func replacingBindings<Other>(_ bindings: [TriggerBinding<Other>]) -> MappingRule<Other> {
        MappingRule<Other>(id: id, name: name, notes: notes, enabled: enabled, condition: condition, bindings: bindings)
    }

    func withBindings(_ bindings: [TriggerBinding<Action>]) -> Self {
        var next = self
        next.bindings = bindings
        return next
    }
}

public struct TriggerBinding<Action: Codable & Hashable & Sendable>: Identifiable, Codable, Hashable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case id, trigger, integerValue, captureAll, enabled, stage, condition, disposition, target, requiredFlags, allowedFlags, outputs
        case exclusivity = "isExclusive"
        case thresholds = "overrides"
        case chord = "chordOptions"
    }

    public var id: UUID
    public var trigger: Trigger
    public var integerValue: Int?
    private var captureAll: Bool?
    public var mandatoryAny: Bool {
        get { captureAll == true }
        set { captureAll = newValue }
    }
    public var enabled: Bool
    public var stage: MappingStage
    public var condition: RuleCondition
    public var disposition: BindingDisposition
    private var exclusivity: Bool?
    public var isExclusive: Bool {
        get { exclusivity != false }
        set { exclusivity = newValue }
    }
    public var target: ActionTarget
    @KeepingUnknown public var outputs: [TriggerBinding<Action>.Output]
    private var thresholds: BindingTiming.Overrides?
    public var overrides: BindingTiming.Overrides {
        get { thresholds ?? .init() }
        set { thresholds = newValue }
    }
    private var chord: JSONDocument<ChordOptions>?
    private var requiredFlags: UInt64
    private var allowedFlags: UInt64?

    public init(
        id: UUID = UUID(), trigger: Trigger, integerValue: Int? = nil, mandatoryAny: Bool = false, enabled: Bool = true, stage: MappingStage = .complexModifications, required: CGEventFlags = [],
        allowed: CGEventFlags? = [], condition: RuleCondition = .always, disposition: BindingDisposition = .run, isExclusive: Bool = true, target: ActionTarget = .focused,
        overrides: BindingTiming.Overrides = .init(), outputs: [TriggerBinding<Action>.Output] = [], chordOptions: ChordOptions? = nil
    ) {
        (self.id, self.trigger, self.enabled, self.stage) = (id, trigger, enabled, stage)
        self.integerValue = integerValue
        (captureAll, exclusivity) = (mandatoryAny, isExclusive)
        (requiredFlags, allowedFlags) = (required.rawValue, allowed?.rawValue)
        (self.condition, self.disposition, self.target) = (condition, disposition, target)
        thresholds = overrides
        chord = chordOptions.map { JSONDocument($0) }
        self.outputs = outputs
    }

    public var required: CGEventFlags {
        get { CGEventFlags(rawValue: requiredFlags) }
        set { requiredFlags = newValue.rawValue }
    }

    public var allowed: CGEventFlags? {
        get { allowedFlags.map(CGEventFlags.init(rawValue:)) }
        set { allowedFlags = newValue?.rawValue }
    }

    public var pattern: EventPattern {
        EventPattern(trigger: trigger, integerValue: integerValue, mandatoryAny: mandatoryAny, required: required, allowed: stage == .simpleModifications ? nil : allowed)
    }

    public subscript(timing shared: BindingTiming) -> BindingTiming {
        get { shared.applying(overrides) }
        set { overrides = newValue.overriding(shared, keeping: overrides) }
    }

    public var chordOptions: ChordOptions? {
        get { chord?.known }
        set { chord = newValue.map { JSONDocument($0, keeping: chord) } }
    }

    public subscript(output id: UUID) -> TriggerBinding<Action>.Output? {
        get { outputs.first { $0.id == id } }
        set { outputs = outputs.flatMap { output in output.id == id ? newValue.map { [$0] } ?? [] : [output] } }
    }

    public func thresholds(under timing: BindingTiming) -> [BindingTiming.Threshold] {
        let grouping: [BindingTiming.Threshold] =
            switch trigger {
            case .chord: [.chord]
            case .sequence: [timing.sequence == nil ? .doublePress : .sequence]
            case .stroke: [timing.strokeTolerance == nil ? .dragDistance : .strokeTolerance]
            case .key, .keyCode, .anyKey, .anyUsage, .button, .anyButton, .control, .movement, .wheel, .anyWheel, .gesture, .axis, .application, .device: []
            }
        let steps: [BindingTiming.Threshold] = trigger.isWheel ? [.stepPause] : [.dragDistance, .stepPause]
        let phases = outputs.flatMap { output -> [BindingTiming.Threshold] in
            switch output.phase {
            case .held: [.longPress]
            case .delayed, .cancelled: [.delay]
            case .alone: [.tapAlone]
            case .doublePress: [.doublePress]
            case .left, .right, .up, .down: steps
            case .pressed, .released, .followedBy, .otherKey, .allReleased, .changed: []
            }
        }
        return Array(chain(grouping, phases).uniqued())
    }

    public mutating func replaceTrigger(with value: Trigger) {
        trigger = value
        integerValue = nil
        chordOptions = nil
    }

    func replacingOutputs<Other>(_ outputs: [TriggerBinding<Other>.Output]) -> TriggerBinding<Other> {
        TriggerBinding<Other>(
            id: id, trigger: trigger, integerValue: integerValue, mandatoryAny: mandatoryAny, enabled: enabled, stage: stage, required: required, allowed: allowed, condition: condition,
            disposition: disposition, isExclusive: isExclusive, target: target, overrides: overrides, outputs: outputs, chordOptions: chordOptions)
    }
}

extension TriggerBinding {
    public struct Output: Identifiable, Codable, Hashable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case id, phase, action, condition, hold, lazy, halt, repeats, taps, otherKeys, group
            case modifierFlags = "flags"
        }

        public var id: UUID
        public var phase: BindingPhase
        public var action: Action
        private var modifierFlags: UInt64
        public var condition: RuleCondition
        @Seconds public var hold: Duration
        public var lazy: Bool
        public var halt: Bool
        public var repeats: Bool
        public var taps: Bool
        public var otherKeys: [EventPattern]
        public var group: Int

        public init(
            id: UUID = UUID(), phase: BindingPhase = .pressed, action: Action, flags: CGEventFlags = [], condition: RuleCondition = .always, hold: Duration = .zero, lazy: Bool = false,
            halt: Bool = false, repeats: Bool = false, taps: Bool = false, otherKeys: [EventPattern] = [], group: Int = 0
        ) {
            (self.id, self.phase, self.action, modifierFlags) = (id, phase, action, flags.rawValue)
            (self.condition, self.lazy, self.halt) = (condition, lazy, halt)
            (self.repeats, self.taps, self.otherKeys, self.group) = (repeats, taps, otherKeys, group)
            self.hold = hold
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                id: fields.decode(UUID.self, forKey: .id), phase: fields.decode(BindingPhase.self, forKey: .phase), action: fields.decode(Action.self, forKey: .action),
                flags: CGEventFlags(rawValue: fields.decode(forKey: .modifierFlags, default: 0)), condition: fields.decode(forKey: .condition, default: .always),
                hold: fields.decode(forKey: .hold, default: Seconds(wrappedValue: Duration.zero)).wrappedValue, lazy: fields.decode(forKey: .lazy, default: false),
                halt: fields.decode(forKey: .halt, default: false), repeats: fields.decode(forKey: .repeats, default: false), taps: fields.decode(forKey: .taps, default: false),
                otherKeys: fields.decode(forKey: .otherKeys, default: []), group: fields.decode(forKey: .group, default: 0))
        }

        public var flags: CGEventFlags {
            get { CGEventFlags(rawValue: modifierFlags) }
            set { modifierFlags = newValue.rawValue }
        }

        public var modifiers: Set<Modifier> {
            get { flags.modifiers }
            set { flags = flags.removing(CGEventFlags(modifiers.subtracting(newValue))).union(CGEventFlags(newValue)) }
        }

        public consuming func moved(to destination: BindingPhase) -> Self {
            phase = destination
            lazy = destination.allowsLazy && lazy
            (repeats, taps) = destination.allowsRepeat ? (repeats, taps) : (false, false)
            return self
        }

        func replacingAction<Other>(with action: Other) -> TriggerBinding<Other>.Output {
            TriggerBinding<Other>.Output(
                id: id, phase: phase, action: action, flags: flags, condition: condition, hold: hold, lazy: lazy, halt: halt, repeats: repeats, taps: taps, otherKeys: otherKeys, group: group)
        }
    }
}
