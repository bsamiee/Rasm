private import Algorithms
internal import Encoding
internal import Foundation
private import IdentifiedCollections
internal import InputMapping

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable struct InputSettings: PreferenceRecord {
    static let defaults = InputTiming(
        dragDistance: 20, stepPause: .milliseconds(100), longPress: .milliseconds(500), tapAlone: .seconds(1), chord: .milliseconds(50), doublePress: .milliseconds(300), debounce: .zero)
    @JSONDocument var timing = defaults
    var unstick = true
}

@DefaultedCodable struct BindingSettings: PreferenceRecord {
    private enum CodingKeys: String, CodingKey { case groups = "rules" }

    private static let defaults = InputRule<ActionValue>(
        name: ActionValue.ring.title, rows: [InputTrigger.gesture(.click, fingers: 3), .control(0x00C3)].map { InputBinding(trigger: $0, outputs: [InputOutput(action: .ring)]) })

    private var groups: IdentifiedArrayOf<JSONDocument<InputRule<ActionValue>>> = [JSONDocument(defaults)]

    init() {}

    init(rules: [InputRule<ActionValue>]) { self.rules = rules }

    var rules: [InputRule<ActionValue>] {
        get { groups.map(\.known) }
        set {
            let updated = newValue.lazy.map { [groups] rule in JSONDocument(rule, keeping: groups[id: rule.id]) }
            groups = IdentifiedArray(updated, uniquingIDsWith: { _, replacement in replacement })
        }
    }

    var rows: [InputBinding<ActionValue>] { groups.flatMap(\.known.rows) }

    subscript(row id: UUID) -> InputBinding<ActionValue>? {
        get { groups.firstNonNil { $0.known.rows.first { $0.id == id } } }
        set {
            let position = groups.indices.firstNonNil { section in groups[section].known.rows.firstIndex { $0.id == id }.map { (section, $0) } }
            switch (position, newValue) {
            case (let (section, offset)?, let row?): groups[section].known.rows[offset] = row
            case (let (section, offset)?, nil): groups[section].known.rows.remove(at: offset)
            case (nil, _): break
            }
        }
    }

    mutating func add(_ row: InputBinding<ActionValue>, to rule: UUID?) -> UUID? {
        switch (rule, rule.flatMap({ groups.index(id: $0) })) {
        case (_, let index?): groups[index].known.rows.append(row)
        case (nil, nil): groups.append(JSONDocument(InputRule(name: "", rows: [row])))
        case (.some, nil): return nil
        }
        return row.id
    }
}

nonisolated enum RecordingTarget: Sendable {
    case find
    case replace(UUID)
    case member(UUID, in: InputTrigger, assign: @MainActor (InputTrigger) -> Void)
    case append(ruleID: UUID)
    case macro(UUID)
}
