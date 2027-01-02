internal import Algorithms
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct MacroSettings: Equatable, Sendable {
    var entries: IdentifiedArrayOf<JSONDocument<Macro<ActionValue, ActionConcurrencyPolicy>>> = []
    @JSONDocument var radialMenu = RadialMenuSlots<SlotContent, String>(SlotContent.defaults)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Preferences {
    func removing(_ macro: UUID, from uses: [ActionUse]) -> Self {
        let action = ActionValue.sequence(.init(rawValue: macro))
        var settings = self
        uses.filter { $0.action == action }.uniqued(on: \.destination).forEach { use in
            switch use.id {
            case .row(let row, _, _):
                var binding = settings.snapshot[binding: row]
                binding?.outputs.removeAll { $0.action == action }
                let enabled = binding?.enabled == true && binding?.outputs.isEmpty == false
                binding?.enabled = enabled
                settings.snapshot[binding: row] = binding
            case .slot(let app, let id): settings.macros.radialMenu[slot: id, in: app] = .empty
            case .step(let owner, let id): settings.macros.entries[id: owner]?.known[step: id] = nil
            }
        }
        settings.macros.entries.remove(id: macro)
        return settings
    }
}

extension Session {
    var macroCandidates: [(usage: Usage.Candidate, name: String, create: @MainActor () -> Void)] {
        let sources = Macro<ActionValue, ActionConcurrencyPolicy>.Sources(store.snapshot)
        return usage.candidates.compactMap { candidate in
            sources.recording(for: candidate.rows).map { recording in
                let name = recording.bindings.map(\.title).formatted(.list(type: .and))
                return (candidate, name, { self.addMacro(named: name, steps: recording.steps()) })
            }
        }
    }

    func addMacro(named name: String, steps: [JSONDocument<Macro<ActionValue, ActionConcurrencyPolicy>.Step>] = [], retrigger: ActionConcurrencyPolicy = .cancelWhileRunning) {
        actions.selectedStep = steps.first?.id
        let macro = Macro(name: name, retrigger: retrigger, steps: steps)
        store.macros.entries.append(JSONDocument(macro))
        navigation.present(.macro(macro.id))
    }
}

extension Macro.Step.Operation where Action == ActionValue, Retrigger == ActionConcurrencyPolicy {
    static var repeated: Self { .times(2, []) }

    var label: (title: String, symbol: String) {
        switch self {
        case .action(let output, _): (String(localized: output.action.descriptor.title), output.action.descriptor.symbol)
        case .wait(let delay): (String(localized: "Wait \(delay.formatted())"), ActionCatalog.Item.wait.label.symbol)
        case .onlyIf: (String(localized: ActionCatalog.Item.onlyIf.label.title), ActionCatalog.Item.onlyIf.label.symbol)
        case .times(let count, _): (String(localized: "Repeat \(count) times"), ActionCatalog.Item.times.label.symbol)
        }
    }
}

extension Macro where Action == ActionValue, Retrigger == ActionConcurrencyPolicy {
    var outline: Outline<JSONDocument<Step>> { Outline(steps, children: \.known.children) }

    subscript(step id: UUID) -> JSONDocument<Step>? {
        get { outline[id]?.item }
        set { steps = steps.replacing(id, with: newValue.map { [$0] } ?? [], children: \.known.children) }
    }

    mutating func insert(_ additions: [JSONDocument<Step>], at selection: UUID?) -> UUID? {
        switch selection.flatMap({ outline[$0] }) {
        case let row? where row.isBranch:
            self[step: row.id]?.known.children = (row.item.known.children ?? []) + additions
            return row.id
        case let row?:
            steps = steps.replacing(row.id, with: [row.item] + additions, children: \.known.children)
            return row.parent
        case nil:
            steps += additions
            return nil
        }
    }
}
