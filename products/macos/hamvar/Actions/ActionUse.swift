internal import CasePaths
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct ActionUse: Identifiable, Sendable {
    @CasePathable enum ID: Hashable, Sendable {
        case row(UUID, BindingPhase, output: UUID? = nil)
        case slot(String?, UUID)
        case step(UUID, UUID)

        fileprivate var option: ActionOption.ID {
            switch self {
            case .row(let row, _, let output): .output(output ?? row)
            case .slot(let bundle, let slot): .slot(slot, application: bundle)
            case .step(_, let step): .step(step)
            }
        }
    }

    @CasePathable enum Content: Sendable {
        case action(ActionValue)
        case level(ActionValue.Level)
    }

    let id: ID
    let title: LocalizedStringResource
    let content: Content

    var destination: ID {
        switch id {
        case .row(let row, let phase, _): .row(row, phase)
        case .slot, .step: id
        }
    }

    var binding: UUID? { id[case: \.row]?.0 }
    var isBinding: Bool { binding != nil }
    var isTrigger: Bool { !id.is(\.step) }
    var action: ActionValue? { content[case: \.action] }

    var kind: ActionValue.Kind {
        switch content {
        case .action(let action): action.descriptor.kind
        case .level(let level): level.kind
        }
    }
}

nonisolated struct ActionOption: Identifiable, Sendable {
    enum ID: Codable, Hashable, Sendable {
        case window(WindowCommandEntity.ID)
        case action(ActionValue)
        case output(UUID)
        case slot(UUID, application: String?)
        case step(UUID)
    }

    let id: ID
    let title: LocalizedStringResource
    let action: ActionValue
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    var actionUses: [ActionUse] {
        let macros = store.macros
        let rows = store.snapshot.bindings.flatMap { row in
            row.outputs.map { output in
                let title: LocalizedStringResource =
                    switch output.phase {
                    case .pressed: "\(row.title)"
                    default: "\(row.title) · \(output.phase.title)"
                    }
                return ActionUse(id: .row(row.id, output.phase, output: output.id), title: title, content: .action(output.action))
            }
        }
        let steps = macros.entries.flatMap { entry in
            let macro = entry.known
            return macro.outline.rows.enumerated().compactMap { number, row in
                row.item.known.operation[case: \.action].map { output in ActionUse(id: .step(macro.id, row.id), title: "\(macro.name) · \(number + 1)", content: .action(output.0.action)) }
            }
        }
        let radialMenu = macros.radialMenu
        func uses(_ slots: [RadialMenuSlot<SlotContent>], for application: String?, path: LocalizedStringResource? = nil) -> [ActionUse] {
            slots.enumerated().filter { path != nil || !radialMenu.isInherited($0.element.id, in: application) }.flatMap { index, slot -> [ActionUse] in
                let parent = path ?? application.map { "\(ApplicationLabel.title(actions.applicationNames[$0]))" } ?? ActionValue.radialMenu.descriptor.title
                let title: LocalizedStringResource = "\(parent) · \(index + 1)"
                return switch slot.content {
                case .action(let action): [ActionUse(id: .slot(application, slot.id), title: title, content: .action(action))]
                case .value(let setting): [ActionUse(id: .slot(application, slot.id), title: title, content: .level(setting.target))]
                case .submenu(let name, let children): uses(children, for: application, path: "\(title) · \(name)")
                case .empty: []
                }
            }
        }
        let scopes: [String?] = [nil] + radialMenu.overrides.keys.sorted().map(Optional.some)
        let slots = scopes.flatMap { uses(radialMenu.resolved(for: $0), for: $0) }
        return rows + slots + steps
    }

    var actionOptions: [ActionOption] {
        let commands = actionChoices.compactMap { action -> ActionOption? in
            let descriptor = action.descriptor
            return switch descriptor.availability {
            case .command: .init(id: descriptor.option ?? .action(action), title: descriptor.name(self), action: action)
            case .saved, .editor: nil
            }
        }
        let fixed = Set(commands.map(\.action))
        let saved = actionUses.compactMap { use in
            use.action.flatMap { action -> ActionOption? in
                let descriptor = action.descriptor
                return switch descriptor.availability {
                case .editor: nil
                case .command where fixed.contains(action): nil
                case .command, .saved: .init(id: use.id.option, title: "\(descriptor.name(self)) · \(use.title)", action: action)
                }
            }
        }
        return commands + saved
    }

    func open(_ use: ActionUse.ID) {
        switch use {
        case .row(let id, let phase, _):
            input.selectedRow = id
            navigation.present(.binding(id, phase: phase))
        case .slot(let bundleID, let id):
            actions.application = bundleID
            actions.selectedSlot = id
            navigation.present(.radialMenu)
        case .step(let id, let step):
            actions.selectedStep = step
            navigation.present(.macro(id))
        }
    }
}
