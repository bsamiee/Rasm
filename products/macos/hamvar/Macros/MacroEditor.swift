internal import Algorithms
internal import CasePaths
internal import CoreTransferable
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct MacroEditor: View {
    let id: UUID
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var expanded: Set<UUID> = []
    @State private var deleting = false

    var body: some View {
        @Bindable var store = session.store
        switch Binding($store.preferences.macros.entries[dynamicMember: \.[id: id]]) {
        case let document?:
            let macro = document.known
            let uses = session.actionUses
            let links = uses.filter { $0.action == .sequence(id) }.uniqued(on: \.destination)
            let callers = uses.callers(of: id)
            HStack(alignment: .top, spacing: spacing.md) {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: spacing.section) {
                            details(macro, links: links)
                            steps(macro, excluding: callers)
                            Button("Delete macro", systemImage: "trash", role: .destructive) {
                                switch links.first {
                                case .some: deleting = true
                                case nil: remove()
                                }
                            }.confirmationDialog("Delete this macro and its references?", isPresented: $deleting) {
                                Button("Delete macro and references", role: .destructive, action: remove)
                            } message: {
                                Text("This removes its actions from bindings, ring slots and other macros. You can undo this change.")
                            }
                        }
                    }.onChange(of: session.actions.selectedStep, initial: true) {
                        switch session.actions.selectedStep {
                        case let active?:
                            expanded.formUnion(macro.wrappedValue.outline.ancestors(of: active))
                            reader.scrollTo(active, anchor: .center)
                        case nil: break
                        }
                    }
                }
                Divider()
                ActionCatalog(tools: .flow { insert([$0], in: macro) }, excluding: callers) { append([.action($0)], in: macro) }
            }.onChange(of: id, initial: true) {
                let outline = macro.wrappedValue.outline
                expanded = Set(outline.rows.filter(\.isBranch).map(\.id))
            }
        case nil: ContentUnavailableView("Macro removed", systemImage: "wand.and.stars")
        }
    }

    private func remove() {
        session.actions.cancel(id)
        var settings = session.store.preferences
        let action = ActionValue.sequence(id)
        session.actionUses.filter { $0.action == action }.uniqued(on: \.destination).forEach { use in
            switch use.id {
            case .row(let row, _, _):
                switch settings.bindings[row: row] {
                case var binding?:
                    binding.outputs.removeAll { $0.action == action }
                    binding.enabled = binding.enabled && !binding.outputs.isEmpty
                    settings.bindings[row: row] = binding
                case nil: break
                }
            case .slot(let app, let slot): settings.macros.ring[slot: slot, in: app] = .empty
            case .step(let owner, let step): settings.macros.entries[id: owner]?.known[step: step] = nil
            }
        }
        settings.macros.entries.remove(id: id)
        session.navigation.dismiss()
        session.store.preferences = settings
    }

    private func details(_ macro: Binding<Macro>, links: [ActionUse]) -> some View {
        let running = session.actions.isRunning(id)
        let activate: () -> Void = running ? { session.actions.cancel(id) } : { session.run(.sequence(id)) }
        return PanelSection {
            HStack {
                TextField("Macro name", text: macro.name)
                Button(running ? "Stop" : "Run now", systemImage: running ? "stop.fill" : "play.fill", action: activate).disabled(macro.steps.wrappedValue.isEmpty && !running)
            }.panelRow()
            HStack(alignment: .firstTextBaseline) {
                Text("Runs from")
                Spacer()
                VStack(alignment: .trailing) {
                    ForEach(links) { link in Button(link.title) { session.open(link.id) }.foregroundStyle(.secondary) }
                    RecordButton(target: .macro(id))
                }
            }.panelRow()
            Picker("Fired again", selection: macro.retrigger) {
                Text("Stops the run").tag(ActionConcurrencyPolicy.cancelWhileRunning)
                Text("Starts again").tag(ActionConcurrencyPolicy.restartLatest)
                Text("Is ignored").tag(ActionConcurrencyPolicy.ignoreWhileRunning)
            }.panelRow()
        }
    }

    private func steps(_ macro: Binding<Macro>, excluding callers: Set<UUID>) -> some View {
        let outline = macro.wrappedValue.outline
        let numbers = Dictionary(uniqueKeysWithValues: zip(outline.rows.lazy.map(\.id), 1...))
        func drop(_ actions: [ActionValue], at anchor: UUID? = nil) {
            let operations = actions.compactMap { action in action.canInsert(excluding: callers) ? Macro.Step.Operation.action(action) : nil }
            append(operations, in: macro, to: anchor)
        }
        return PanelSection("Steps") {
            OutlineRows(
                outline, expanded: $expanded,
                onMove: { ids, destination in
                    let steps = macro.wrappedValue.steps
                    macro.wrappedValue.steps = steps.moving(ids, to: destination, children: \.known.children) ?? steps
                    expanded.formUnion([destination.collectionID].compactMap(\.self))
                }
            ) { entry in
                let operation = entry.known.operation
                VStack(alignment: .leading, spacing: spacing.item) {
                    HStack {
                        Text(numbers[entry.id, default: 0], format: .number).monospacedDigit().foregroundStyle(.secondary)
                        Button(session.title(for: operation), systemImage: operation.symbol) { session.actions.selectedStep = entry.id }.fontWeight(
                            session.actions.selectedStep == entry.id ? .semibold : .regular)
                        Spacer()
                        ReorderButtons(entry.id)
                        Button("Remove step", systemImage: "minus.circle") {
                            macro.wrappedValue[step: entry.id] = nil
                            expanded.remove(entry.id)
                            session.actions.selectedStep = outline[entry.id]?.parent
                        }.labelStyle(.iconOnly)
                    }
                    if session.actions.selectedStep == entry.id, let step = Binding(macro[dynamicMember: \.[step: entry.id]]) { fields(step.known.operation, excluding: callers) }
                }.id(entry.id).panelRow(.detail).contentShape(.rect).dropDestination(for: ActionValue.self, isEnabled: true) { actions, _ in drop(actions, at: entry.id) }.dropDestination(
                    for: ActionCatalog.Item.self, isEnabled: true
                ) { items, _ in insert(items, in: macro, to: entry.id) }
            }
            Button("Add step", systemImage: session.actions.selectedStep == nil ? "plus.circle.fill" : "plus.circle") { session.actions.selectedStep = nil }.panelRow()
        }.dropDestination(for: ActionValue.self, isEnabled: true) { actions, _ in drop(actions) }.dropDestination(for: ActionCatalog.Item.self, isEnabled: true) { items, _ in insert(items, in: macro)
        }
    }

    @ViewBuilder private func fields(_ operation: Binding<Macro.Step.Operation>, excluding callers: Set<UUID>) -> some View {
        switch operation.wrappedValue {
        case .action:
            if let output = operation[case: \.action] {
                ActionEditor(action: output.0, excluding: callers)
                Picker("Target", selection: output.target) {
                    Text("From trigger").tag(InputTarget?.none)
                    Text("Focused").tag(InputTarget.focused)
                    Text("Under pointer").tag(InputTarget.underPointer)
                }
                HStack {
                    ForEach(Modifier.allCases, id: \.self) { modifier in Toggle(modifier.symbol, isOn: output.modifiers[dynamicMember: \.[contains: modifier]]) }
                    TextField("Hold", value: output.hold.milliseconds, format: .number)
                    Text("ms").foregroundStyle(.secondary)
                }.toggleStyle(.button)
            }
        case .wait:
            operation[case: \.wait].map { duration in
                HStack {
                    TextField("Wait", value: duration.milliseconds, format: .number)
                    Text("ms").foregroundStyle(.secondary)
                }
            }
        case .onlyIf: operation[case: \.onlyIf].map { ConditionEditor(condition: $0.0) }
        case .times: operation[case: \.times].map { repeatCount in Stepper("Repeat \(repeatCount.0.wrappedValue) times", value: repeatCount.0, in: 1...Int.max) }
        }
    }

    private func insert(_ items: [ActionCatalog.Item], in macro: Binding<Macro>, to anchor: UUID? = nil) {
        append(
            items.compactMap { item in
                switch item {
                case .wait: .wait(session.store.preferences.input.timing.stepPause)
                case .onlyIf: .onlyIf(.all([]), [])
                case .times: .times(2, [])
                case .folder, .value: nil
                }
            }, in: macro, to: anchor)
    }

    private func append(_ operations: [Macro.Step.Operation], in macro: Binding<Macro>, to anchor: UUID? = nil) {
        let steps = operations.map { JSONDocument(Macro.Step(operation: $0)) }
        let parent = macro.wrappedValue.insert(steps, at: anchor ?? session.actions.selectedStep)
        expanded.formUnion([parent].compactMap(\.self))
        session.actions.selectedStep = steps.last?.id ?? session.actions.selectedStep
    }
}
