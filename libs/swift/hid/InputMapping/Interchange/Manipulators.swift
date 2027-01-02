internal import CoreGraphics
internal import CoreHID
internal import Encoding
internal import Foundation
internal import Keyboard
internal import Pointer

// --- [TIMING] --------------------------------------------------------------------------

extension MappingValue {
    static let thresholds: [MappingField: BindingTiming.Threshold] = [.simultaneousWindow: .chord, .aloneTimeout: .tapAlone, .heldThreshold: .longPress, .delay: .delay]

    var parameters: (timing: BindingTiming.Overrides, scroll: Double?) {
        get throws(MappingRefusal) {
            let speed = MappingField.scrollSpeed
            _ = try record(allowing: Set(Self.thresholds.keys).union([speed]))
            var result = BindingTiming.Overrides()
            try Self.thresholds.forEach { key, threshold throws(MappingRefusal) in
                let duration = try self[key]?.integer(Int32.self)
                result[threshold] = duration.map { max(0, min(Double($0), threshold == .chord ? 1000 : .infinity)) }
            }
            let percent = try self[speed]?.integer(Int32.self)
            return (result, percent.map { Double(min(10000, max(1, $0))) / 100 })
        }
    }
}

// --- [INPUT] ---------------------------------------------------------------------------

extension MappingValue {
    static let orders: [String: ChordOptions.Order] = ["insensitive": .any, "strict": .forward, "strict_inverse": .reverse]
    static let releases: [String: ChordOptions.Release] = ["any": .first, "all": .last]

    private var options: ChordOptions {
        get throws(MappingRefusal) {
            _ = try record(allowing: [.keyDownOrder, .keyUpOrder, .keyUpWhen, .allowsInterruption, .toAfterKeyUp, .description])
            return try ChordOptions(
                pressOrder: self[.keyDownOrder]?.named { Self.orders[$0] } ?? .any, releaseOrder: self[.keyUpOrder]?.named { Self.orders[$0] } ?? .any,
                endsOn: self[.keyUpWhen]?.named { Self.releases[$0] } ?? .first, allowsInterruption: self[.allowsInterruption]?.boolean ?? false)
        }
    }

    private func trigger(member: Bool = false) throws(MappingRefusal) -> Trigger {
        let keys: Set<MappingField> = member ? [.description] : [.description, .integerValue, .modifiers, .simultaneousOptions]
        let (event, item) = try selected(Event.self, allowing: keys)
        switch event {
        case .usage(let page):
            let usage = try item.usage(on: page)
            switch usage.page {
            case .button: return try .button(MappingRefusal.require(MouseButton(usage.hid), or: item.refusal(.malformed)))
            default: return Trigger(usage.hid)
            }
        case .special(.control):
            let control = try item.integer(UInt16.self)
            try MappingRefusal.require(control > 0, item.refusal(.malformed))
            return .control(control)
        case .special(.any):
            switch try item.choice(UsageName.Page.self) {
            case .button: return .anyButton
            case .desktop: throw item.refusal(.unsupported)
            case let page: return .anyUsage(page: page.code)
            }
        case .special(.simultaneous) where !member:
            let events = try item.entries().map { input throws(MappingRefusal) in try input.trigger(member: true) }
            try MappingRefusal.require(!events.isEmpty, item.refusal(.missing))
            return .chord(events)
        default: throw item.refusal(.unsupported)
        }
    }

    private func pattern(_ trigger: Trigger) throws(MappingRefusal) -> EventPattern {
        let flags = self[.modifiers]
        _ = try flags?.record(allowing: [.mandatory, .optional])
        let required = try flags?[.mandatory]?.modifiers ?? []
        let extras = try flags?[.optional]?.modifiers ?? []
        return try EventPattern(
            trigger: trigger, integerValue: self[.integerValue]?.integer(), mandatoryAny: required.contains(.any), required: CGEventFlags(required.map(\.flags)),
            allowed: extras.contains(.any) ? nil : CGEventFlags(extras.map(\.flags)))
    }

    private func otherOutputs(group: Int) throws(MappingRefusal) -> [TriggerBinding<MappingAction>.Output] {
        _ = try record(allowing: [.otherKeys, .to])
        let patterns = try self[.otherKeys]?.entries().map { item throws(MappingRefusal) in try item.pattern(item.trigger()) } ?? []
        let results = try self[.to]?.outputs(.otherKey, otherKeys: patterns, group: group) ?? []
        switch (patterns.isEmpty, results.isEmpty) {
        case (true, _): return []
        case (false, true): return [.blocking(patterns, group: group)]
        case (false, false): return results
        }
    }
}

// --- [BINDINGS] ------------------------------------------------------------------------

extension TriggerBinding.Output where Action == MappingAction {
    static func blocking(_ patterns: [EventPattern], group: Int, id: UUID = UUID()) -> Self {
        Self(id: id, phase: .otherKey, action: .usage(page: UsageName.Page.keyboard.code, usage: 0), otherKeys: patterns, group: group)
    }
}

extension MappingValue {
    enum Manipulator: String {
        case basic
        case mouse = "mouse_basic"
        case scroll = "mouse_motion_to_scroll"
        case directions = "mouse_motion_and_wheel_to_key"
    }

    static let phases: [(MappingField, BindingPhase)] = [(.to, .pressed), (.toIfAlone, .alone), (.toIfHeldDown, .held), (.toAfterKeyUp, .released)]
    static let delayed: [(MappingField, BindingPhase)] = [(.toIfInvoked, .delayed), (.toIfCanceled, .cancelled)]
    static let directions: [(MappingField, BindingPhase)] = [(.left, .left), (.right, .right), (.up, .up), (.down, .down)]
    static let sources: [String: Trigger] = ["xy": .movement, "wheels": .anyWheel, "vertical_wheel": .wheel(.vertical), "horizontal_wheel": .wheel(.horizontal)]

    private func lists(_ fields: [(MappingField, BindingPhase)]) throws(MappingRefusal) -> [TriggerBinding<MappingAction>.Output] {
        try fields.map { name, phase throws(MappingRefusal) in try self[name]?.outputs(phase) ?? [] }.flatMap(\.self)
    }

    private func scrolling(speed: Double) throws(MappingRefusal) -> KeyboardRemapper.MotionScroll {
        _ = try record(allowing: [.momentumScrollEnabled, .speedMultiplier, .threshold, .recentDuration, .directionLockThreshold, .scrollInterval])
        var result = KeyboardRemapper.MotionScroll()
        result.momentum = try self[.momentumScrollEnabled]?.boolean ?? result.momentum
        result.speed = try (self[.speedMultiplier]?.number ?? result.speed) * speed
        result.threshold = try self[.threshold]?.integer() ?? result.threshold
        result.recentDuration = try self[.recentDuration]?.duration ?? result.recentDuration
        result.directionLock = try self[.directionLockThreshold]?.integer() ?? result.directionLock
        result.interval = try self[.scrollInterval]?.duration ?? result.interval
        return result
    }

    private func motionOptions<T: RawRepresentable & Hashable>(_ field: MappingField) throws(MappingRefusal) -> Set<T> where T.RawValue == String {
        let items = try self[field]?.entries() ?? []
        return try Set(items.map { item throws(MappingRefusal) in try item.choice(T.self) })
    }

    private func bindings(scrollSpeed: Double) throws(MappingRefusal) -> [TriggerBinding<MappingAction>] {
        let kind = try field(.type).choice(Manipulator.self)
        let common: Set<MappingField> = [.type, .from, .description, .conditions, .parameters]
        let overrides = try self[.parameters]?.parameters
        var timing = overrides?.timing ?? .init()
        let pattern: EventPattern
        let chord: ChordOptions?
        let outputs: [TriggerBinding<MappingAction>.Output]
        switch kind {
        case .basic:
            _ = try record(allowing: common.union(Self.phases.map(\.0)).union([.toIfOtherKeyPressed, .toDelayedAction]))
            let from = try field(.from)
            pattern = try from.pattern(from.trigger())
            let options = from[.simultaneousOptions]
            chord = try options?.options
            let delay = self[.toDelayedAction]
            _ = try delay?.record(allowing: Set(Self.delayed.map(\.0)))
            let groups = try self[.toIfOtherKeyPressed]?.entries() ?? []
            let other = try groups.enumerated().map { index, item throws(MappingRefusal) in try item.otherOutputs(group: index) }.flatMap(\.self)
            let release = try options?[.toAfterKeyUp]?.outputs(.allReleased) ?? []
            outputs = try lists(Self.phases) + other + release + (delay?.lists(Self.delayed) ?? [])
        case .directions:
            _ = try record(allowing: common.union([.to]))
            let from = try field(.from)
            _ = try from.record(allowing: [.source, .modifiers, .threshold, .sampling, .cooldown])
            let input = try from.field(.source).named { Self.sources[$0] }
            pattern = try from.pattern(input)
            chord = nil
            timing[.sampling] = try from[.sampling]?.number ?? 100
            timing[.stepPause] = try from[.cooldown]?.number ?? 100
            timing[input == .movement ? .dragDistance : .wheelDistance] = try from[.threshold]?.number ?? (input == .movement ? 20 : 1)
            let to = try field(.to)
            _ = try to.record(allowing: Set(Self.directions.map(\.0)))
            outputs = try to.lists(Self.directions)
        case .scroll:
            _ = try record(allowing: common.union([.options]))
            let from = self[.from] ?? Self(.object([:]), at: path + [MappingField.from.rawValue])
            _ = try from.record(allowing: [.modifiers])
            pattern = try from.pattern(.movement)
            chord = nil
            let options = self[.options] ?? Self(.object([:]), at: path + [MappingField.options.rawValue])
            let scroll = try options.scrolling(speed: overrides?.scroll ?? scrollSpeed)
            outputs = [.init(phase: .changed, action: .scroll(scroll))]
        case .mouse:
            _ = try record(allowing: [.type, .conditions, .description, .parameters, .swap, .flip, .discard])
            let transform = try KeyboardRemapper.MotionTransform(swapping: motionOptions(.swap), flipping: motionOptions(.flip), discarding: motionOptions(.discard))
            let condition = try conditions
            let triggers: [Trigger] = transform == KeyboardRemapper.MotionTransform(swapping: []) ? [] : [.movement, .anyWheel]
            return triggers.map { trigger in
                TriggerBinding(trigger: trigger, allowed: nil, condition: condition, isExclusive: false, overrides: timing, outputs: [.init(phase: .changed, action: .motion(transform))])
            }
        }
        return try [
            TriggerBinding(
                trigger: pattern.trigger, integerValue: pattern.integerValue, mandatoryAny: pattern.mandatoryAny, required: pattern.required, allowed: pattern.allowed, condition: conditions,
                disposition: outputs.isEmpty ? .consume : .run, isExclusive: false, overrides: timing, outputs: outputs, chordOptions: chord)
        ]
    }

    func rule(scrollSpeed: Double) throws(MappingRefusal) -> MappingRule<MappingAction> {
        let enabled = try self[.enabled]?.boolean ?? true
        let source: Self
        switch (self[.evalJS], enabled) {
        case (let script?, false):
            _ = try script.string
            return try MappingRule(name: self[.description]?.string ?? "", enabled: false)
        case (let script?, true): source = try Self(MappingDocument.evaluate(script.string, at: script.path, mode: .document).value, at: script.path)
        case (nil, _): source = self
        }
        let manipulators = try source.field(.manipulators).entries()
        try MappingRefusal.require(!manipulators.isEmpty, source.refusal(.missing))
        let bindings = try manipulators.map { item throws(MappingRefusal) in try item.bindings(scrollSpeed: scrollSpeed) }.flatMap(\.self)
        let description: String =
            switch try source[.description]?.string {
            case let stated?: stated
            case nil: try manipulators.first?[.description]?.string ?? ""
            }
        let notes = try source[.descriptionNotes]?.multiline
        return MappingRule(name: description, notes: notes, enabled: enabled, bindings: bindings)
    }

    func pair(stage: MappingStage, scope: RuleCondition) throws(MappingRefusal) -> TriggerBinding<MappingAction> {
        _ = try record(allowing: [.from, .to, .enabled])
        let from = try field(.from)
        let input = try from.pattern(from.trigger())
        let outputs = try field(.to).outputs(.pressed)
        return try TriggerBinding(
            trigger: input.trigger, integerValue: input.integerValue, mandatoryAny: input.mandatoryAny, enabled: self[.enabled]?.boolean ?? true, stage: stage,
            required: stage == .functionKeys ? [] : input.required, allowed: nil, condition: scope, disposition: stage.disposition(for: outputs), isExclusive: false, outputs: outputs)
    }
}

extension MappingStage {
    func disposition(for outputs: [TriggerBinding<MappingAction>.Output]) -> BindingDisposition {
        switch (self, outputs.isEmpty) {
        case (_, false): .run
        case (.functionKeys, true): .pass
        case (.simpleModifications, true), (.complexModifications, true): .consume
        }
    }
}
