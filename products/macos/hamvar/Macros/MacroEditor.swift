internal import Algorithms
internal import CasePaths
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct MacroEditor: View {
    let id: UUID
    @Environment(Session.self) private var session

    var body: some View {
        @Bindable var store = session.store
        switch $store.macros.entries.element(id: id) {
        case let document?: MacroDocument(macro: document.known).id(id)
        case nil: ContentUnavailableView("Macro removed", systemImage: "wand.and.stars")
        }
    }
}

private struct MacroDocument: View {
    @Binding var macro: Macro<ActionValue, ActionConcurrencyPolicy>

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var expanded: Set<UUID>
    @State private var isConfirming = false
    @State private var position = ScrollPosition(idType: UUID.self)

    init(macro: Binding<Macro<ActionValue, ActionConcurrencyPolicy>>) {
        _macro = macro
        _expanded = State(initialValue: Set(macro.wrappedValue.outline.rows.filter(\.isBranch).map(\.id)))
    }

    var body: some View {
        let links = session.actionUses.filter { $0.action == .sequence(.init(rawValue: macro.id)) }.uniqued(on: \.destination)
        let callers = Macro<ActionValue, ActionConcurrencyPolicy>.callers(of: macro.id, in: session.store.macros.entries.lazy.map(\.known)) { $0[case: \.sequence]?.rawValue }
        HStack(alignment: .top, spacing: spacing.md) {
            ScrollView {
                VStack(spacing: spacing.section) {
                    details(links)
                    steps(excluding: callers)
                    PanelSection { removal(from: links) }
                }
            }.scrollPosition($position).focusSection()
            Divider()
            ActionCatalog(tools: .flow { item in add(.items([item]), excluding: callers) }, excluding: callers) { action in add(.actions([action]), excluding: callers) }.focusSection()
        }.onChange(of: session.actions.selectedStep, initial: true) { _, step in reveal(step) }
    }

    private func reveal(_ step: UUID?) {
        expanded = step.map { id in expanded.union(macro.outline.ancestors(of: id)) } ?? expanded
        position = step.map { id in ScrollPosition(id: id, anchor: .center) } ?? position
    }

    private func add(_ entry: CatalogEntry, at anchor: UUID? = nil, excluding callers: Set<UUID>) {
        let operations: [Macro<ActionValue, ActionConcurrencyPolicy>.Step.Operation] =
            switch entry {
            case .actions(let actions): actions.filter { $0[case: \.sequence].map { callers.contains($0.rawValue) } != true }.map { .action(.init(action: $0)) }
            case .items(let items): items.compactMap(operation)
            }
        let steps = operations.map { operation in JSONDocument(Macro<ActionValue, ActionConcurrencyPolicy>.Step(operation: operation)) }
        let parent = macro.insert(steps, at: anchor ?? session.actions.selectedStep)
        expanded.formUnion([parent].compactMap(\.self))
        session.actions.selectedStep = steps.last?.id ?? session.actions.selectedStep
    }

    private func operation(for item: ActionCatalog.Item) -> Macro<ActionValue, ActionConcurrencyPolicy>.Step.Operation? {
        switch item {
        case .wait: .wait(session.store.snapshot.timing.stepPause)
        case .onlyIf: .onlyIf(.always, [])
        case .times: .repeated
        case .submenu, .value: nil
        }
    }

    private func removal(from uses: [ActionUse]) -> some View {
        let remove = {
            session.actions.cancel(macro.id)
            session.navigation.editors.step(.back)
            session.store.value = session.store.value.removing(macro.id, from: uses)
        }
        let activate: () -> Void = uses.isEmpty ? remove : { isConfirming = true }
        return Button("Delete macro", systemImage: Theme.panel.symbols.delete.name, role: .destructive, action: activate).buttonStyle(.menuRow(dismissesPanel: false)).confirmationDialog(
            "Delete this macro and its references?", isPresented: $isConfirming
        ) {
            Button("Delete macro and references", role: .destructive, action: remove)
        } message: {
            Text("This removes its actions from bindings, radial menu slots and other macros. You can undo this change.")
        }
    }

    private func details(_ links: [ActionUse]) -> some View {
        let isRunning = session.actions.isRunning(macro.id)
        return PanelSection(rows: Theme.panel.menu.row) {
            LabeledContent("Name") {
                HStack {
                    EditableCell(Text("Macro name"), value: $macro.name, rule: .nonEmpty())
                    let run: (title: LocalizedStringResource, symbol: String, action: () -> Void) =
                        isRunning
                        ? ("Stop", "stop.fill", { session.actions.cancel(macro.id) }) : ("Run now", Theme.panel.symbols.play.name, { session.actions.run(.sequence(.init(rawValue: macro.id))) })
                    Button(run.title, systemImage: run.symbol, action: run.action).labelStyle(.iconOnly).buttonStyle(.borderless).disabled(macro.steps.isEmpty && !isRunning)
                }
            }
            LabeledContent("Runs from") {
                VStack(alignment: .trailing) {
                    ForEach(links) { link in
                        Button(link.title, systemImage: link.isBinding ? Theme.panel.symbols.commands.name : ActionValue.radialMenu.descriptor.symbol) { session.open(link.id) }.buttonStyle(.plain)
                            .foregroundStyle(.theme(.secondary))
                    }
                    RecordButton(target: .macro(macro.id))
                }
            }.help("Set in Bindings or on a radial menu slot")
            Picker("Fired again", selection: $macro.retrigger) {
                Text("Stops the run").tag(ActionConcurrencyPolicy.cancelWhileRunning)
                Text("Starts again").tag(ActionConcurrencyPolicy.restartLatest)
                Text("Is ignored").tag(ActionConcurrencyPolicy.ignoreWhileRunning)
            }.help("What its trigger does while it runs")
        }
    }

    private func steps(excluding callers: Set<UUID>) -> some View {
        let outline = macro.outline
        let numbers = Dictionary(uniqueKeysWithValues: zip(outline.rows.lazy.map(\.id), 1...))
        return PanelSection {
            OutlineRows(outline, expanded: $expanded, onMove: move) { entry in
                $macro.steps.element(id: entry.id, children: \.known.children).map { step in
                    MacroStepRow(operation: step.known.operation, id: entry.id, number: numbers[entry.id, default: 0], callers: callers) { remove(entry.id, selecting: outline[entry.id]?.parent) }
                        .modifier(RowMetrics.detail).catalogDrop { dropped in add(dropped, at: entry.id, excluding: callers) }.id(entry.id)
                }
            }
            Button {
                session.actions.selectedStep = nil
            } label: {
                Label("Step", systemImage: Theme.panel.symbols.add.name).foregroundStyle(.theme(.secondary))
            }.buttonStyle(.menuRow(dismissesPanel: false)).help("Drag an action from the catalog here, or press and choose one to add it at the end")
        }.catalogDrop { dropped in add(dropped, excluding: callers) }
    }

    private func move(_ ids: [UUID], to destination: ReorderDifference<UUID, UUID?>.Destination) {
        macro.steps = macro.steps.moving(ids, to: destination, children: \.known.children) ?? macro.steps
        expanded.formUnion([destination.collectionID].compactMap(\.self))
    }

    private func remove(_ step: UUID, selecting parent: UUID?) {
        macro[step: step] = nil
        expanded.remove(step)
        session.actions.selectedStep = parent
    }
}

private struct MacroStepRow: View {
    @Binding var operation: Macro<ActionValue, ActionConcurrencyPolicy>.Step.Operation
    let id: UUID
    let number: Int
    let callers: Set<UUID>
    let remove: () -> Void

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        let isSelected = session.actions.selectedStep == id
        let action = $operation[case: \.action]?.0.action
        let (inline, expanded): (Binding<ActionValue>?, Binding<ActionValue>?) = action.map { $0.wrappedValue.descriptor.kind.isInline } == true ? (action, nil) : (nil, action)
        VStack(alignment: .leading, spacing: spacing.item) {
            HStack {
                Button(action: select) {
                    Label {
                        Text(number, format: .number).monospacedDigit().foregroundStyle(.theme(.secondary))
                    } icon: {
                        Image(systemName: operation.label.symbol)
                    }
                }.buttonStyle(.plain).accessibilityLabel(session.title(for: operation)).accessibilityAddTraits(isSelected ? .isSelected : [])
                parameter(inline).fontWeight(isSelected ? .semibold : .regular).frame(maxWidth: .infinity, alignment: .leading)
                Menu("Arrange step", systemImage: "line.3.horizontal") {
                    ReorderButtons(id)
                    Button("Remove step", systemImage: Theme.panel.symbols.remove.name, role: .destructive, action: remove)
                }.menuStyle(.accessory()).shownOnHover()
            }.hoverScope()
            isSelected || operation.is(\.onlyIf) ? details(expanded) : nil
        }
    }

    @ContentBuilder private func parameter(_ inline: Binding<ActionValue>?) -> some View {
        $operation[case: \.wait].map { duration in NumberField("Wait", value: duration.units(of: .milliseconds(1)), scale: .durations(in: .milliseconds(1)), unit: Text("ms")) }
        $operation[case: \.times].map { repeats in Stepper("Repeat \(repeats.0.wrappedValue) times", value: repeats.0, in: 1...Int.max) }
        inline.map { action in ActionEditor(action: action, excluding: callers) }
        (operation.is(\.onlyIf) || (operation.is(\.action) && inline == nil)) ? Button(session.title(for: operation), action: select).buttonStyle(.plain) : nil
    }

    private func details(_ expanded: Binding<ActionValue>?) -> some View {
        Group {
            $operation[case: \.action].map { output in
                Group {
                    expanded.map { action in ActionEditor(action: action, excluding: callers) }
                    ConditionEditor(condition: output.0.condition)
                    Picker("Target", selection: output.target) {
                        Text("From trigger").tag(ActionTarget?.none)
                        ForEach(ActionTarget.allCases, id: \.self) { target in Text(verbatim: target.title).tag(target) }
                    }
                    HStack {
                        TabRow("Modifiers", Modifier.allCases.map { Identified($0, id: \.self) }, selection: .init(output.0.modifiers)) { PickerOption($0.value.symbol) }.buttonSizing(.fitted)
                        NumberField("Hold", value: output.0.hold.units(of: .milliseconds(1)), scale: .durations(in: .milliseconds(1)), unit: Text("ms"))
                    }
                }
            }
            $operation[case: \.onlyIf].map { branch in ConditionEditor(condition: branch.0) }
        }
    }

    private func select() { session.actions.selectedStep = id }
}
