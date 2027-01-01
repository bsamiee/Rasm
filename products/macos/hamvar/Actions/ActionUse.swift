internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct ActionUse: Identifiable, Sendable {
    enum ID: Hashable, Sendable {
        case row(UUID, InputPhase, output: UUID? = nil)
        case slot(String?, UUID)
        case step(UUID, UUID)

        var identifier: String {
            switch self {
            case .row(let row, _, let output): "output.\((output ?? row).uuidString)"
            case .slot(let bundle, let slot): ["slot", bundle, slot.uuidString].compactMap(\.self).joined(separator: ".")
            case .step(_, let step): "step.\(step.uuidString)"
            }
        }
    }

    var destination: ID {
        switch id {
        case .row(let row, let phase, _): .row(row, phase)
        case .slot, .step: id
        }
    }

    var binding: UUID? {
        switch id {
        case .row(let row, _, _): row
        case .slot, .step: nil
        }
    }

    var isBinding: Bool { binding != nil }

    var isTrigger: Bool {
        switch id {
        case .row, .slot: true
        case .step: false
        }
    }

    let id: ID
    let title: String
    enum Content: Sendable {
        case action(ActionValue)
        case level(ActionValue.Level)
    }

    let content: Content

    var action: ActionValue? {
        switch content {
        case .action(let action): action
        default: nil
        }
    }

    var kind: ActionValue.Kind {
        switch content {
        case .action(let action): action.kind
        case .level(let level): level.kind
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionValue {
    func canInsert(excluding callers: Set<UUID>) -> Bool {
        switch self {
        case .sequence(let id): !callers.contains(id)
        default: true
        }
    }
}

extension Array where Element == ActionUse {
    func callers(of id: UUID) -> Set<UUID> {
        let edges = compactMap { use -> (UUID, UUID)? in
            switch (use.action, use.id) {
            case (.sequence(let called)?, .step(let owner, _)): (called, owner)
            default: nil
            }
        }
        let incoming = Dictionary(grouping: edges, by: \.0)
        var seen: Set<UUID> = [id]
        var pending = [id]
        while let next = pending.popLast() { pending.append(contentsOf: incoming[next, default: []].compactMap { _, owner in seen.insert(owner).inserted ? owner : nil }) }
        return seen
    }
}

extension Session {
    var actionUses: [ActionUse] {
        let preferences = store.preferences
        let rows = preferences.bindings.rows.flatMap { row in
            row.outputs.map { output in
                let title = output.phase == .pressed ? row.title : "\(row.title) · \(output.phase.title)"
                return ActionUse(id: .row(row.id, output.phase, output: output.id), title: title, content: .action(output.action))
            }
        }
        let steps = preferences.macros.entries.flatMap { entry in
            let macro = entry.known
            return macro.outline.rows.enumerated().compactMap { number, row -> ActionUse? in
                switch row.item.known.operation {
                case .action(let action, _, _, _): ActionUse(id: .step(macro.id, row.id), title: "\(macro.name) · \(number + 1)", content: .action(action))
                default: nil
                }
            }
        }
        let ring = preferences.macros.ring
        func uses(_ slots: [Ring.Slot], for application: String?, path: String) -> [ActionUse] {
            slots.enumerated().flatMap { index, slot -> [ActionUse] in
                let title = "\(path) · \(index + 1)"
                switch application {
                case let key? where ring.slots[id: slot.id] != nil && ring.overrides[key]?[slot.id] == nil: return []
                default: break
                }
                switch slot.content {
                case .action(let action): return [ActionUse(id: .slot(application, slot.id), title: title, content: .action(action))]
                case .value(let setting): return [ActionUse(id: .slot(application, slot.id), title: title, content: .level(setting.target))]
                case .folder(let name, let children): return uses(children, for: application, path: "\(title) · \(name)")
                case .empty: return []
                }
            }
        }
        let slots = uses(Array(ring.slots), for: nil, path: "Ring")
        let overrides = ring.overrides.keys.sorted().flatMap { application in uses(ring.resolved(for: application), for: application, path: application) }
        return rows + slots + overrides + steps
    }

    var actionOptions: [(id: String, title: String, action: ActionValue)] {
        let commands = actions.catalog
        let fixed = Set(commands)
        let saved = actionUses.compactMap { use -> (String, String, ActionValue)? in
            switch use.action {
            case nil, .sequence, .configuration: nil
            case let action? where fixed.contains(action): nil
            case let action?: (use.id.identifier, "\(title(for: action)) · \(use.title)", action)
            }
        }
        return commands.map { ($0.identifier, title(for: $0), $0) } + saved
    }

    func open(_ use: ActionUse.ID) {
        switch use {
        case .row(let id, let phase, _):
            input.selectedRow = id
            navigation.present(.binding(id, phase: phase))
        case .slot(let bundleID, let id):
            actions.application = bundleID
            actions.selectedSlot = id
            navigation.present(.ring)
        case .step(let id, let step):
            actions.selectedStep = step
            navigation.present(.macro(id))
        }
    }

    func run(_ action: ActionValue) { Task { do { try await actions.perform(action) } catch { report(error) } } }
}
