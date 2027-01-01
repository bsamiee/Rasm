private import Algorithms
private import AppKit
internal import Encoding
internal import Foundation
internal import HamvarKeyboardProtocol
internal import InputMapping
internal import Keyboard
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable struct KeyboardSettings: PreferenceRecord {
    var remap = false
    var layout = KeyboardReport.StandardType.ansi
    var beforeLogin = false
    var keysWithoutDevice = false
    private var options: [Device.ID: JSONDocument<KeyboardOptions>] = [:]
    var cancelWindow = Duration.milliseconds(50)

    subscript(_ id: Device.ID) -> KeyboardOptions {
        get { options[id]?.known ?? .init() }
        set {
            let entry = JSONDocument(newValue, keeping: options[id])
            options[id] = entry == JSONDocument(KeyboardOptions()) ? nil : entry
        }
    }
}

nonisolated struct KeyboardRules: Sendable {
    let snapshot: RuleSnapshot<KeyboardOutput>
    let forwarded: Set<InputTrigger>
    let outputKeys: Set<InputTrigger>
    let outputs: [UUID: InputOutput<ActionValue>]

    @MainActor init(_ source: RuleSnapshot<ActionValue>) {
        let enabled = source.rules.filter(\.enabled)
        let rows = enabled.flatMap(\.rows).filter(\.enabled)
        let outputs = rows.lazy.filter { $0.disposition == .run }.flatMap(\.outputs)
        forwarded = Self.participants(in: rows)
        outputKeys = Set(outputs.compactMap(\.action.emittedTrigger).filter { $0.usage != nil })
        let delay = Duration.seconds(NSEvent.keyRepeatDelay)
        let interval = Duration.seconds(NSEvent.keyRepeatInterval)
        func timing(_ value: InputTiming) -> InputTiming {
            var adjusted = value
            adjusted.repeatDelay = value.repeatDelay ?? delay
            adjusted.repeatInterval = value.repeatInterval ?? interval
            return adjusted
        }
        let local = enabled.compactMap { group -> InputRule<ActionValue>? in
            let bindings = group.rows.filter { $0.enabled && $0.trigger.isKeyboardInput }.map { row in
                var binding = row
                binding.timing = row.timing.map(timing)
                binding.outputs = row.disposition == .run ? row.outputs : []
                return binding
            }
            return bindings.isEmpty ? nil : InputRule(id: group.id, name: "", condition: group.condition, rows: bindings)
        }
        snapshot = RuleSnapshot(rules: local, timing: timing(source.timing)).map { KeyboardOutput($0.action) }
        self.outputs = local.lazy.flatMap(\.rows).flatMap(\.outputs).keyed(by: \.id, resolvingConflictsWith: { _, first, _ in first })
    }

    var secured: RuleSnapshot<KeyboardOutput> {
        let groups = snapshot.rules.compactMap { rule -> InputRule<KeyboardOutput>? in
            let rows = rule.rows.filter { row in
                row.outputs.allSatisfy { output in
                    switch output.action {
                    case .action, .variable: false
                    case .key, .modifiers, .sticky, .light: true
                    }
                }
            }
            return rows.isEmpty ? nil : InputRule(id: rule.id, name: "", condition: rule.condition, rows: rows)
        }
        return RuleSnapshot(rules: groups, timing: snapshot.timing)
    }

    private static func participants(in rows: [InputBinding<ActionValue>]) -> Set<InputTrigger> {
        let groups = rows.compactMap { row -> (keys: Set<InputTrigger>, mixed: Bool)? in
            let outputs = row.disposition == .run ? row.outputs : []
            let substitutions = row.stage == .substitution ? outputs.filter { $0.phase == .pressed }.compactMap(\.action.emittedTrigger) : []
            let members = Set(row.trigger.leaves).union(substitutions)
            let keys = members.filter(\.isKeyboardInput)
            let motion = outputs.contains { output in
                switch output.phase {
                case .left, .right, .up, .down, .changed: true
                default: false
                }
            }
            let mixed = motion || keys.count != members.count
            return keys.isEmpty || !mixed && keys.count == 1 ? nil : (keys, mixed)
        }
        let starts = Set(groups.lazy.filter(\.mixed).flatMap(\.keys))
        let edges = groups.lazy.flatMap { group in group.keys.lazy.map { ($0, group.keys) } }
        let adjacent = starts.isEmpty ? [:] : Dictionary(edges, uniquingKeysWith: { neighbors, members in neighbors.union(members) })
        let connected = sequence(state: (pending: starts, seen: Set<InputTrigger>())) { state in
            state.pending.popFirst().map { key in
                state.seen.insert(key)
                state.pending.formUnion(adjacent[key, default: []].subtracting(state.seen))
                return key
            }
        }
        return adjacent[.anyKey] == nil ? Set(connected) : [.anyKey]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyboardOutput {
    fileprivate nonisolated init(_ action: ActionValue) {
        self =
            switch action {
            case .usage(let page, let usage): .key(page: page, usage: usage)
            case .modifiers(let modifiers): .modifiers(modifiers)
            case .sticky(let modifiers): .sticky(modifiers)
            case .capsLockLED(let enabled): .light(enabled)
            case .variable(let name, let value): .variable(name, value)
            default: .action
            }
    }
}
