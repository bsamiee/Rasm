internal import CasePaths
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable struct MacroSettings: PreferenceRecord {
    private enum CodingKeys: String, CodingKey {
        case entries = "macros"
        case ring
    }

    var entries: IdentifiedArrayOf<JSONDocument<Macro>> = []
    @JSONDocument var ring = Ring()

    var macros: IdentifiedArrayOf<Macro> { IdentifiedArray(uniqueElements: entries.lazy.map(\.known)) }
}

@DefaultedCodable nonisolated struct Macro: Equatable, Identifiable, Sendable {
    struct Step: Codable, Equatable, Identifiable, Sendable {
        @CasePathable enum Operation: Codable, Equatable, Sendable {
            case action(ActionValue, target: InputTarget? = nil, modifiers: Set<Modifier> = [], hold: Duration = .zero)
            case wait(Duration)
            case onlyIf(InputCondition, [JSONDocument<Step>])
            case times(Int, [JSONDocument<Step>])

            var title: String {
                switch self {
                case .action(let action, _, _, _): action.title
                case .wait(let delay): "Wait \(delay.formatted())"
                case .onlyIf: "Only if"
                case .times(let count, _): "Repeat × \(count)"
                }
            }

            var symbol: String {
                switch self {
                case .action(let action, _, _, _): action.symbol
                case .wait: "hourglass"
                case .onlyIf: "line.3.horizontal.decrease.circle"
                case .times: "repeat"
                }
            }
        }

        var id = UUID()
        var operation: Operation

        var children: [JSONDocument<Self>]? {
            get {
                switch operation {
                case .onlyIf(_, let children), .times(_, let children): children
                case .action, .wait: nil
                }
            }
            set {
                switch operation {
                case .onlyIf(let condition, _): operation = .onlyIf(condition, newValue ?? [])
                case .times(let count, _): operation = .times(count, newValue ?? [])
                case .action, .wait: ()
                }
            }
        }
    }

    var id = UUID()
    var name: String
    var retrigger: ActionConcurrencyPolicy = .cancelWhileRunning
    var steps: [JSONDocument<Step>] = []

    var outline: Outline<JSONDocument<Step>> { Outline(steps, children: \.known.children) }

    subscript(step id: UUID) -> JSONDocument<Step>? {
        get { outline[id]?.item }
        set {
            let path = Array(outline.ancestors(of: id).reversed()) + [id]
            func edit(_ items: inout [JSONDocument<Step>], at path: ArraySlice<UUID>) {
                switch items.firstIndex(where: { $0.id == path.first }) {
                case let index? where path.count == 1: items.replaceSubrange(index...index, with: [newValue].compactMap(\.self))
                case let index?:
                    var children = items[index].known.children ?? []
                    edit(&children, at: path.dropFirst())
                    items[index].known.children = children
                case nil: break
                }
            }
            edit(&steps, at: path[...])
        }
    }

    mutating func insert(_ additions: [JSONDocument<Step>], at selection: UUID?) -> UUID? {
        let outline = outline
        let selected = selection.flatMap { outline[$0] }
        let parent = selected.flatMap { $0.isBranch ? $0.id : $0.parent }
        let siblings = outline.children(of: parent)
        let insertion = selected.flatMap { siblings.firstIndex(of: $0.id) }.map { $0 + 1 } ?? siblings.count
        switch parent {
        case let parent?: self[step: parent]?.known.children?.insert(contentsOf: additions, at: insertion)
        case nil: steps.insert(contentsOf: additions, at: insertion)
        }
        return parent
    }
}

@DefaultedCodable nonisolated struct Ring: Equatable, Sendable {
    struct Value: Codable, Equatable, Sendable {
        var target: ActionValue.Level
        var range = ActionValue.Level.scale.range
        var step = ActionValue.Level.scale.increment
        var acceptsOnClick = false

        var scale: NumericScale { NumericScale(in: range, step: step).restricted(to: ActionValue.Level.scale.range) }
    }

    struct Slot: Codable, Equatable, Identifiable, Sendable {
        @CasePathable enum Content: Codable, Equatable, Sendable {
            case empty
            case action(ActionValue)
            case value(Value)
            case folder(String, [Slot])

            var title: String {
                switch self {
                case .empty: "Add slot"
                case .action(let action): action.title
                case .value(let value): value.target.title
                case .folder(let name, _): name
                }
            }

            var symbol: String {
                switch self {
                case .empty: "plus"
                case .action(let action): action.symbol
                case .value(let value): value.target.symbol
                case .folder: "folder"
                }
            }

            var children: [Slot]? { self[case: \.folder]?.1 }
        }

        var id = UUID()
        var content: Content
    }

    var center: Double = 24
    var slots: IdentifiedArrayOf<Slot> = [
        .init(content: .action(.system(.missionControl))), .init(content: .action(.system(.expose))), .init(content: .action(.system(.screenshot))), .init(content: .action(.muteInput)),
        .init(content: .value(.init(target: .volume))), .init(content: .value(.init(target: .brightness))),
        .init(content: .folder("Spaces", [.init(content: .action(.window(.space(.previous)))), .init(content: .action(.window(.space(.next))))])), .init(content: .empty)
    ]
    var overrides: [String: [UUID: Slot.Content]] = [:]

    func resolved(for application: String?) -> [Slot] {
        let overlay = application.flatMap { overrides[$0] } ?? [:]
        return slots.map { Slot(id: $0.id, content: overlay[$0.id] ?? $0.content) }
    }

    mutating func assign(_ content: Slot.Content?, to id: UUID, in application: String?) {
        switch application {
        case let name?:
            overrides[name, default: [:]][id] = content
            overrides[name] = overrides[name]?.isEmpty == true ? nil : overrides[name]
        case nil: slots[id: id]?.content = content ?? .empty
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    var macroCandidates: [Usage.Candidate] {
        let sources = store.preferences.bindings.macroSources
        return usage.candidates.filter { sources($0) != nil }
    }

    func makeMacro(from candidate: Usage.Candidate) {
        switch store.preferences.bindings.macroSources(candidate) {
        case nil: break
        case let rows?:
            let steps = rows.flatMap { rule, row in
                let actions = row.outputs.flatMap { output in
                    let step = Macro.Step(operation: .action(output.action, target: row.target, modifiers: output.modifiers, hold: output.hold))
                    return output.condition.wrap([JSONDocument(step)])
                }
                return rule.wrap(row.condition.wrap(actions))
            }
            add(Macro(name: rows.map { $0.1.title }.joined(separator: " → "), steps: steps))
        }
    }

    func add(_ macro: Macro) {
        actions.selectedStep = macro.steps.first?.id
        store.preferences.macros.entries.append(JSONDocument(macro))
        navigation.present(.macro(macro.id))
    }
}

extension BindingSettings {
    fileprivate var macroSources: (Usage.Candidate) -> [(InputCondition, InputBinding<ActionValue>)]? {
        let enabled = rules.filter(\.enabled).flatMap { rule in rule.rows.filter(\.enabled).map { (rule.condition, $0) } }
        let bound = Set(enabled.map { $0.1.trigger })
        let sources = Dictionary(
            enabled.compactMap { condition, row in
                let outputs = row.outputs
                let known = row.disposition == .run && !outputs.isEmpty && outputs.allSatisfy { $0.phase == outputs.first?.phase && !$0.lazy && !$0.halt && !$0.repeats }
                return known ? (row.id, (condition, row)) : nil
            }, uniquingKeysWith: { first, _ in first })
        return { candidate in
            let rows = candidate.rows.compactMap { sources[$0] }
            return rows.count == candidate.rows.count && !rows.isEmpty && !bound.contains(.sequence(rows.map { $0.1.trigger })) ? rows : nil
        }
    }
}

extension InputCondition {
    fileprivate func wrap(_ steps: [JSONDocument<Macro.Step>]) -> [JSONDocument<Macro.Step>] { self == .all([]) ? steps : [JSONDocument(Macro.Step(operation: .onlyIf(self, steps)))] }
}
