internal import Algorithms
internal import CoreGraphics
internal import CoreHID
internal import Encoding
public import Foundation
internal import Keyboard
internal import Pointer

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension MappingDocument {
    public static func encode(_ rule: MappingRule<MappingAction>) throws(MappingRefusal) -> Data {
        let writer = RuleEncoding(path: [])
        let stage = try MappingRefusal.require(rule.bindings.first?.stage, or: MappingRefusal([], .missing))
        switch stage {
        case .simpleModifications, .functionKeys: return try data(writer.configuration(rule, stage: stage))
        case .complexModifications:
            let encoded = try writer.encode(rule)
            return try data(rule.enabled ? encoded : .mapping([.title: .string(rule.name), .rules: .array([encoded])]))
        }
    }
}

extension TriggerBinding where Action == MappingAction {
    fileprivate var transformsMotion: Bool {
        switch outputs.first?.action {
        case .motion?: true
        default: false
        }
    }
}

struct RuleEncoding {
    let path: [String]
    private var unsupported: MappingRefusal { MappingRefusal(path, .unsupported) }

    func configuration(_ rule: MappingRule<MappingAction>, stage: MappingStage) throws(MappingRefusal) -> JSONValue {
        try MappingRefusal.require(rule.condition.isAlways && rule.enabled && rule.notes == nil, unsupported)
        let field: MappingField = stage == .simpleModifications ? .simpleModifications : .fnFunctionKeys
        let scopes = Array(rule.bindings.chunked(on: \.condition))
        let conditions = scopes.map(\.0)
        try MappingRefusal.require(Set(conditions).count == conditions.count && (!conditions.contains(.always) || conditions.last == .always), unsupported)
        var profile: [MappingField: JSONValue] = [.name: .string(rule.name), .selected: .bool(true)]
        let devices = try scopes.map { condition, bindings throws(MappingRefusal) -> JSONValue? in
            let pairs = try bindings.map { binding throws(MappingRefusal) -> JSONValue in
                try MappingRefusal.require(binding.stage == stage && binding.target == .focused && binding.overrides.isEmpty && binding.chordOptions == nil, unsupported)
                try MappingRefusal.require(!binding.isExclusive && binding.allowed == nil && binding.disposition == stage.disposition(for: binding.outputs), unsupported)
                try MappingRefusal.require(binding.outputs.allSatisfy { $0.phase == .pressed } && (stage != .functionKeys || binding.required.isEmpty), unsupported)
                return try .mapping([.from: .object(from(binding.pattern)), .to: .array(binding.outputs.map(output)), .enabled: .bool(binding.enabled)])
            }
            switch condition {
            case .deviceMatching(let pattern): return .mapping([.identifiers: device(pattern), field: .array(pairs)])
            case .all(let children) where children.isEmpty:
                profile[field] = .array(pairs)
                return nil
            default: throw unsupported
            }
        }
        profile[.devices] = .array(devices.compactMap(\.self))
        return .mapping([.profiles: .array([.mapping(profile)])])
    }

    func encode(_ rule: MappingRule<MappingAction>) throws(MappingRefusal) -> JSONValue {
        try MappingRefusal.require(!rule.bindings.isEmpty, unsupported)
        let groups = rule.bindings.chunked { first, next in first.trigger == .movement && next.trigger == .anyWheel && first.transformsMotion && next.transformsMotion }
        let bindings = try groups.enumerated().map { index, group throws(MappingRefusal) in
            let writer = RuleEncoding(path: path + [MappingField.manipulators.rawValue, String(index)])
            let first = try MappingRefusal.require(group.first, or: writer.unsupported)
            try MappingRefusal.require(group.count == (first.transformsMotion ? 2 : 1), writer.unsupported)
            let encoded = try writer.manipulator(first, group: rule.condition)
            try group.dropFirst().forEach { binding throws(MappingRefusal) in try MappingRefusal.require(writer.manipulator(binding, group: rule.condition) == encoded, writer.unsupported) }
            return encoded
        }
        var result: [MappingField: JSONValue] = [.enabled: .bool(rule.enabled), .description: .string(rule.name), .manipulators: .array(bindings)]
        result[.descriptionNotes] = rule.notes.map { .array($0.components(separatedBy: "\n").map(JSONValue.string)) }
        return .mapping(result)
    }

    private func usage(_ page: UInt16, _ code: UInt16) throws(MappingRefusal) -> [String: JSONValue] {
        let name = try MappingRefusal.require(UsageName(HIDUsage(page: page, usage: code)), or: unsupported)
        return [name.page.rawValue: name.name.map(JSONValue.string) ?? .integer(Int128(code))]
    }

    private func flags(_ flags: CGEventFlags?) throws(MappingRefusal) -> JSONValue {
        switch flags {
        case nil: return try .array([.string(MappingRefusal.require(UsageName.Flag.any.name, or: unsupported))])
        case let flags?:
            let names = UsageName.Flag.matching(flags)
            try MappingRefusal.require(CGEventFlags(names.map(\.flags)) == flags, unsupported)
            return .array(names.compactMap(\.name).sorted().map(JSONValue.string))
        }
    }

    private func event(_ trigger: Trigger) throws(MappingRefusal) -> [String: JSONValue] {
        switch trigger {
        case .key(let page, let code): return try usage(page, code)
        case .button(let button): return [UsageName.Page.button.rawValue: .integer(Int128(button.rawValue + 1))]
        case .anyButton: return [MappingValue.Event.Special.any.rawValue: .string(UsageName.Page.button.rawValue)]
        case .anyUsage(let code):
            let page = try MappingRefusal.require(UsageName.Page.allCases.first { $0.code == code && $0 != .desktop }, or: unsupported)
            return [MappingValue.Event.Special.any.rawValue: .string(page.rawValue)]
        case .control(let code) where code > 0: return [MappingValue.Event.Special.control.rawValue: .integer(Int128(code))]
        case .chord(let inputs) where !inputs.isEmpty:
            return try [
                MappingValue.Event.Special.simultaneous.rawValue: .array(
                    inputs.map { input throws(MappingRefusal) in
                        try MappingRefusal.require(input.members == nil, unsupported)
                        return try .object(event(input))
                    })
            ]
        default: throw unsupported
        }
    }

    private func from(_ input: EventPattern) throws(MappingRefusal) -> [String: JSONValue] {
        var fields = try event(input.trigger)
        fields[.integerValue] = input.integerValue.map { .integer(Int128($0)) }
        fields[.modifiers] = try modifiers(input)
        return fields
    }

    private func milliseconds(_ duration: Duration) throws(MappingRefusal) -> JSONValue { try .integer(MappingRefusal.require(Int128(exactly: duration / .milliseconds(1)), or: unsupported)) }

    private func manipulator(_ binding: TriggerBinding<MappingAction>, group: RuleCondition) throws(MappingRefusal) -> JSONValue {
        try MappingRefusal.require(binding.enabled && binding.stage == .complexModifications && binding.target == .focused && !binding.isExclusive, unsupported)
        try MappingRefusal.require(binding.disposition == binding.stage.disposition(for: binding.outputs), unsupported)
        let direction: Set<BindingTiming.Threshold> = [.sampling, .stepPause, binding.trigger == .movement ? .dragDistance : .wheelDistance]
        let permitted = Set(MappingValue.thresholds.values).union(MappingValue.sources.values.contains(binding.trigger) ? direction : [])
        try MappingRefusal.require(BindingTiming.Threshold.allCases.allSatisfy { permitted.contains($0) || binding.overrides[$0] == nil }, unsupported)
        let conditions = try predicates(.all([group, binding.condition]))
        var fields: [MappingField: JSONValue] = [.conditions: .array(conditions)]
        let parameters = MappingValue.thresholds.compactMapValues { threshold in binding.overrides[threshold].map(JSONValue.number) }
        fields[.parameters] = .mapping(parameters)
        let outputs = Dictionary(grouping: binding.outputs, by: \.phase)
        func lists(_ phases: [(MappingField, BindingPhase)]) throws(MappingRefusal) -> [MappingField: JSONValue] {
            let pairs = try phases.map { key, phase throws(MappingRefusal) -> (MappingField, JSONValue)? in
                try outputs[phase].map { values throws(MappingRefusal) in (key, .array(try values.map(output))) }
            }
            return Dictionary(uniqueKeysWithValues: pairs.compactMap(\.self))
        }
        switch binding.trigger {
        case .movement where outputs[.changed] != nil, .anyWheel where outputs[.changed] != nil:
            let item = try MappingRefusal.require(binding.outputs.first, or: unsupported)
            try MappingRefusal.require(binding.outputs.count == 1 && item.condition.isAlways && item.flags.isEmpty && item.hold == .zero && !item.halt && !item.lazy && !item.repeats, unsupported)
            switch item.action {
            case .motion(let transform):
                try MappingRefusal.require(binding.allowed == nil && binding.required.isEmpty && !binding.mandatoryAny && binding.integerValue == nil, unsupported)
                fields[.type] = .string(MappingValue.Manipulator.mouse.rawValue)
                fields.merge(try motion(transform)) { _, new in new }
            case .scroll(let options) where binding.trigger == .movement:
                fields[.type] = .string(MappingValue.Manipulator.scroll.rawValue)
                fields[.from] = try .mapping([.modifiers: modifiers(binding.pattern)])
                fields[.options] = try .mapping([
                    .momentumScrollEnabled: .bool(options.momentum), .speedMultiplier: .number(options.speed), .threshold: .integer(Int128(options.threshold)),
                    .recentDuration: milliseconds(options.recentDuration), .directionLockThreshold: .integer(Int128(options.directionLock)), .scrollInterval: milliseconds(options.interval)
                ])
            default: throw unsupported
            }
        case .movement, .wheel, .anyWheel:
            let source = try MappingRefusal.require(MappingValue.sources.first { $0.value == binding.trigger }?.key, or: unsupported)
            try MappingRefusal.require(Set(outputs.keys).isSubset(of: Set(MappingValue.directions.map(\.1))), unsupported)
            fields[.type] = .string(MappingValue.Manipulator.directions.rawValue)
            let distance: BindingTiming.Threshold = binding.trigger == .movement ? .dragDistance : .wheelDistance
            var input: [MappingField: JSONValue] = try [.source: .string(source), .modifiers: modifiers(binding.pattern)]
            input[.sampling] = binding.overrides[.sampling].map(JSONValue.number)
            input[.cooldown] = binding.overrides[.stepPause].map(JSONValue.number)
            input[.threshold] = binding.overrides[distance].map(JSONValue.number)
            fields[.from] = .mapping(input)
            fields[.to] = try .mapping(lists(MappingValue.directions))
        default:
            let allowed = Set(MappingValue.phases.map(\.1) + MappingValue.delayed.map(\.1) + [.otherKey, .allReleased])
            try MappingRefusal.require(Set(outputs.keys).isSubset(of: allowed), unsupported)
            var input = try from(binding.pattern)
            let delayed = try lists(MappingValue.delayed)
            fields[.type] = .string(MappingValue.Manipulator.basic.rawValue)
            fields.merge(try lists(MappingValue.phases)) { _, value in value }
            fields[.toDelayedAction] = delayed.isEmpty ? nil : .mapping(delayed)
            fields[.toIfOtherKeyPressed] = try outputs[.otherKey].map { values throws(MappingRefusal) in
                let groups = values.chunked { $0.group == $1.group && $0.otherKeys == $1.otherKeys }
                let entries = try groups.map { items throws(MappingRefusal) -> JSONValue in
                    let keys = try MappingRefusal.require(items.first?.otherKeys, or: unsupported)
                    try MappingRefusal.require(!keys.isEmpty, unsupported)
                    let patterns = try keys.map { key throws(MappingRefusal) in try JSONValue.object(from(key)) }
                    let targets = try items.filter { items.count > 1 || $0 != .blocking(keys, group: $0.group, id: $0.id) }.map(output)
                    return .mapping([.otherKeys: .array(patterns), .to: .array(targets)])
                }
                return .array(entries)
            }
            let chord = binding.chordOptions ?? ChordOptions()
            var options: [MappingField: JSONValue] = [.allowsInterruption: .bool(chord.allowsInterruption)]
            options[.keyDownOrder] = MappingValue.orders.first { $0.value == chord.pressOrder }.map { .string($0.key) }
            options[.keyUpOrder] = MappingValue.orders.first { $0.value == chord.releaseOrder }.map { .string($0.key) }
            options[.keyUpWhen] = MappingValue.releases.first { $0.value == chord.endsOn }.map { .string($0.key) }
            options[.toAfterKeyUp] = try outputs[.allReleased].map { list throws(MappingRefusal) in try .array(list.map(output)) }
            input[.simultaneousOptions] = binding.chordOptions == nil && outputs[.allReleased] == nil ? nil : .mapping(options)
            fields[.from] = .object(input)
        }
        return .mapping(fields)
    }

    private func modifiers(_ input: EventPattern) throws(MappingRefusal) -> JSONValue { try .mapping([.mandatory: flags(input.mandatoryAny ? nil : input.required), .optional: flags(input.allowed)]) }

    private func motion(_ transform: KeyboardRemapper.MotionTransform) throws(MappingRefusal) -> [MappingField: JSONValue] {
        let movement = transform.movement
        let wheel = transform.wheel
        let pairs: [(MappingDocument.Device.Pair, Bool)] = [(.xy, movement.isSwapped), (.wheels, wheel.isSwapped)]
        let swapping = Set(pairs.filter(\.1).map(\.0))
        let reference = KeyboardRemapper.MotionTransform(swapping: swapping)
        let axes: [(MappingDocument.Device.Axis, Bool, Bool)] = [
            (.x, movement.scale.x != reference.movement.scale.x, movement.discarded.contains(.horizontal)),
            (.y, movement.scale.y != reference.movement.scale.y, movement.discarded.contains(.vertical)),
            (.horizontal, wheel.scale.x != reference.wheel.scale.x, wheel.discarded.contains(.horizontal)), (.vertical, wheel.scale.y != reference.wheel.scale.y, wheel.discarded.contains(.vertical))
        ]
        let flipping = Set(axes.filter(\.1).map(\.0))
        let discarding = Set(axes.filter(\.2).map(\.0))
        let projected = KeyboardRemapper.MotionTransform(swapping: swapping, flipping: flipping, discarding: discarding)
        try MappingRefusal.require(transform == projected, unsupported)
        func names<T: RawRepresentable & Hashable>(_ set: Set<T>) -> JSONValue where T.RawValue == String { .array(set.map(\.rawValue).sorted().map(JSONValue.string)) }
        return [.swap: names(swapping), .flip: names(flipping), .discard: names(discarding)]
    }

    private func output(_ value: TriggerBinding<MappingAction>.Output) throws(MappingRefusal) -> JSONValue {
        try MappingRefusal.require(!value.repeats && (value.phase == .otherKey || value.otherKeys.isEmpty), unsupported)
        var fields = try action(value.action)
        fields[.modifiers] = try flags(value.flags)
        fields[.conditions] = try .array(predicates(value.condition))
        fields[.hold] = try milliseconds(value.hold)
        fields[.lazy] = .bool(value.lazy)
        fields[.halt] = .bool(value.halt)
        fields[.repetition] = .bool(!value.taps)
        return .object(fields)
    }
}

// --- [ACTIONS] -------------------------------------------------------------------------

extension RuleEncoding {
    private func action(_ action: MappingAction) throws(MappingRefusal) -> [String: JSONValue] {
        let field: MappingValue.Event.Special
        let value: JSONValue
        switch action {
        case .usage(let page, let code): return try usage(page, code)
        case .button(let button): return try event(.button(button))
        case .input: return [MappingValue.Event.Special.input.rawValue: .bool(true)]
        case .pointer(let mouse):
            try MappingRefusal.require(mouse.buttons.isEmpty, unsupported)
            field = .mouse
            let movement = mouse.movement * MappingValue.mouseCountsPerStep
            let wheel = mouse.wheel * MappingValue.mouseCountsPerStep
            value = .mapping([.x: .number(movement.x), .y: .number(movement.y), .horizontalWheel: .number(wheel.x), .verticalWheel: .number(wheel.y), .speedMultiplier: .number(mouse.speed)])
        case .motion, .scroll: throw unsupported
        case .light:
            field = .light
            value = try .string(MappingRefusal.require(MappingValue.lights.first { $0.value == action }?.key, or: unsupported))
        case .sticky(let flag, let change):
            field = .sticky
            let key = try MappingRefusal.require(flag.name, or: unsupported)
            value = .object([key: .string(change.rawValue)])
        case .variable(let assignment):
            field = .variable
            var fields: [MappingField: JSONValue] = [.name: .string(assignment.name)]
            func mutation(_ change: VariableAssignment.Mutation, onRelease: Bool) throws(MappingRefusal) -> [MappingField: JSONValue] {
                let literal: MappingField = onRelease ? .keyUpValue : .value
                let expression: MappingField = onRelease ? .keyUpExpression : .expression
                switch change {
                case .set(let value): return [literal: value.json]
                case .expression(let formula): return [expression: .string(formula.source)]
                case .sequence(let steps) where steps.count == 2:
                    switch (steps.first, steps.last) {
                    case (.set(let value)?, .expression(let formula)?): return [literal: value.json, expression: .string(formula.source)]
                    default: throw unsupported
                    }
                case .unset where !onRelease && assignment.up == nil: return [.type: .string(MappingValue.Operation.unset.rawValue)]
                case .unchanged where !onRelease && assignment.up != nil: return [:]
                default: throw unsupported
                }
            }
            fields.merge(try mutation(assignment.down, onRelease: false)) { _, value in value }
            let release = try assignment.up.map { item throws(MappingRefusal) in try mutation(item, onRelease: true) } ?? [:]
            fields.merge(release) { _, value in value }
            value = .mapping(fields)
        case .shell(let text):
            field = .shell
            value = .string(text)
        case .inputSource(let choices):
            field = .source
            value = .array(choices.map(source))
        case .notification(let id, let text, let duration):
            field = .notification
            var message: [MappingField: JSONValue] = [.id: .string(id), .text: .string(text)]
            message[.duration] = try duration.map(milliseconds)
            value = .mapping(message)
        case .userCommand(let endpoint, let payload):
            field = .userCommand
            var command: [MappingField: JSONValue] = [.payload: payload]
            command[.endpoint] = endpoint.map(JSONValue.string)
            value = .mapping(command)
        case .doubleClick(let button):
            field = .software
            let code = try MappingRefusal.require(button.cgMouseButton, or: unsupported)
            value = .object([MappingValue.Software.click.rawValue: .mapping([.button: .integer(Int128(code.rawValue))])])
        case .sleep(let delay):
            field = .software
            value = try .object([MappingValue.Software.sleep.rawValue: .mapping([.delayMilliseconds: milliseconds(delay)])])
        case .open(let application):
            field = .software
            let properties: [MappingField: JSONValue]
            switch application {
            case .identifier(let id): properties = [.bundleIdentifier: .string(id)]
            case .path(let path): properties = [.filePath: .string(path)]
            case .history(let index, let exclusion):
                try MappingRefusal.require(exclusion.position == 0, unsupported)
                properties = [.historyIndex: .integer(Int128(index)), .excludedBundles: patterns(exclusion.identifiers), .excludedPaths: patterns(exclusion.executables)]
            }
            value = .object([MappingValue.Software.open.rawValue: .mapping(properties)])
        case .position(let x, let y, let screen, let origin, let fallback):
            field = .software
            func coordinate(_ value: MappingAction.Coordinate) -> JSONValue {
                switch value {
                case .points(let points): .integer(Int128(points))
                case .percent(let percent): .string("\(percent)%")
                }
            }
            var properties: [MappingField: JSONValue] = [.x: coordinate(x), .y: coordinate(y), .relativeTo: .string(origin.rawValue), .fallbackTo: .string(fallback.rawValue)]
            properties[.screen] = screen.map { .integer(Int128($0)) }
            value = .object([MappingValue.Software.position.rawValue: .mapping(properties)])
        }
        return [field.rawValue: value]
    }
}

// --- [PREDICATES] ----------------------------------------------------------------------

extension RuleEncoding {
    private func patterns(_ patterns: [TextPattern]) -> JSONValue { .array(patterns.map { .string($0.source) }) }

    private func source(_ source: InputSourcePattern) -> JSONValue {
        let fields: [MappingField: TextPattern?] = [.language: source.language, .inputSourceID: source.id, .inputModeID: source.modeID]
        return .mapping(fields.compactMapValues { $0.map { .string($0.source) } })
    }

    private func device(_ pattern: DevicePattern) -> JSONValue {
        var fields = MappingValue.traits.compactMapValues { pattern.traits[$0].map(JSONValue.bool) }
        fields[.vendorID] = pattern.vendorID.map { .integer(Int128($0)) }
        fields[.productID] = pattern.productID.map { .integer(Int128($0)) }
        fields[.locationID] = pattern.locationID.map { .integer(Int128($0)) }
        fields[.deviceAddress] = pattern.address.map { .string($0.spelling) }
        fields[.serialNumber] = pattern.serialNumber.map(JSONValue.string)
        fields[.transport] = pattern.transport.map(JSONValue.string)
        return .mapping(fields)
    }

    private func predicates(_ condition: RuleCondition, inverted: Bool = false) throws(MappingRefusal) -> [JSONValue] {
        let kind: MappingValue.Predicate
        var fields: [MappingField: JSONValue]
        switch condition {
        case .all(let children) where !inverted: return try children.map { child throws(MappingRefusal) in try predicates(child) }.flatMap(\.self)
        case .not(let child): return try predicates(child, inverted: !inverted)
        case .applicationMatching(let pattern) where pattern.position == 0:
            kind = .application
            fields = [.bundleIdentifiers: patterns(pattern.identifiers), .filePaths: patterns(pattern.executables)]
        case .variable(let key, let value):
            kind = .variable
            fields = [.name: .string(key), .value: value.json]
        case .expression(let expression):
            kind = .expression
            fields = [.expression: .string(expression.source)]
        case .changed:
            kind = .changed
            fields = [.value: .bool(true)]
        case .any, .keyboardType, .deviceMatching, .presentMatching, .inputSourceMatching:
            let alternatives: [RuleCondition]
            switch condition {
            case .any(let choices): alternatives = choices
            default: alternatives = [condition]
            }
            let options = try alternatives.map { option throws(MappingRefusal) -> (MappingValue.Predicate, MappingField, JSONValue) in
                switch option {
                case .keyboardType(let type):
                    let name = try MappingRefusal.require(MappingValue.layouts.first { $0.value == type }?.key, or: unsupported)
                    return (.keyboard, .keyboardTypes, .string(name))
                case .deviceMatching(let pattern): return (.device, .identifiers, device(pattern))
                case .presentMatching(let pattern): return (.present, .identifiers, device(pattern))
                case .inputSourceMatching(let pattern): return (.source, .inputSources, source(pattern))
                default: throw unsupported
                }
            }
            let first = try MappingRefusal.require(options.first, or: unsupported)
            try MappingRefusal.require(options.allSatisfy { $0.0 == first.0 }, unsupported)
            kind = first.0
            fields = [first.1: .array(options.map(\.2))]
        default: throw unsupported
        }
        fields[.type] = .string(kind.rawValue + (inverted ? "_unless" : "_if"))
        return [.mapping(fields)]
    }
}
