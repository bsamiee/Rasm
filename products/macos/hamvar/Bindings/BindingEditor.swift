internal import Color
internal import CoreTransferable
private import Files
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import OrderedCollections
internal import SwiftUI
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct BindingEditor: View {
    let id: UUID
    var phase: BindingPhase?

    @Environment(Session.self) private var session
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.theme.spacing) private var spacing
    @State private var selection: BindingPhase?
    @State private var position = ScrollPosition()

    var body: some View {
        @Bindable var store = session.store
        switch Binding($store.snapshot[dynamicMember: \.[binding: id]]) {
        case let row?:
            let binding = row.wrappedValue
            let active = selection ?? phase ?? binding.outputs.first?.phase ?? .pressed
            HStack(alignment: .top, spacing: spacing.lg) {
                ScrollView {
                    VStack(spacing: spacing.section) {
                        TriggerEditor(row: row)
                        switch binding.disposition {
                        case .run: actions(for: row, active: active)
                        case .pass, .consume: Button("Run actions", systemImage: "play") { row.disposition.wrappedValue = .run }.help("Enable the saved outputs for this trigger")
                        }
                        PanelSection("When", rows: Theme.panel.menu.row) { ConditionEditor(condition: row.condition) }
                        TimingControls(scope: .binding(row))
                        Button("Delete binding", systemImage: symbols.delete.name, role: .destructive) {
                            session.navigation.editors.step(.back)
                            store.snapshot[binding: id] = nil
                        }
                    }.scrollTargetLayout()
                }.scrollPosition($position).onChange(of: phase, initial: true) { _, target in position = target.map { ScrollPosition(id: $0, anchor: .top) } ?? position }
                Divider()
                ActionCatalog { action in
                    let output = TriggerBinding<ActionValue>.Output(phase: active, action: action)
                    row.wrappedValue.outputs.append(output)
                    position.scrollTo(id: output.id)
                }.disabled(binding.disposition != .run)
            }
        case nil: ContentUnavailableView("Binding removed", systemImage: symbols.shortcuts.name)
        }
    }

    @ContentBuilder private func actions(for row: Binding<TriggerBinding<ActionValue>>, active: BindingPhase) -> some View {
        let grouped = row.wrappedValue.outputsByPhase
        let columns = grouped.keys.union([active]).map { phase in BoardColumn(id: phase, title: "\(phase.title)", cards: grouped[phase] ?? []) }
        let board = Board(columns)
        let commit: (Board<BindingPhase, TriggerBinding<ActionValue>.Output>?, BindingPhase) -> Void = { updated, phase in
            row.outputs.wrappedValue = updated?.columns.flatMap { column in column.cards.map { $0.phase == column.id ? $0 : $0.moved(to: column.id) } } ?? row.outputs.wrappedValue
            selection = updated == nil ? selection : phase
        }
        let move: ([UUID], ReorderDifference<UUID, BindingPhase>.Destination) -> Void = { ids, destination in commit(board?.moving(ids, to: destination), destination.collectionID) }
        PanelSection {
            ForEach(columns) { column in
                PhaseEditor(
                    phase: column.id, outputs: column.cards, row: row, isSelected: active == column.id, select: { selection = $0 },
                    insert: { added, destination in commit(board?.inserting(added, at: destination), column.id) }
                ).id(column.id)
            }
        }.reorders(steps: { board?.steps(for: $0) ?? [] }, move: move).reorderContainer(for: TriggerBinding<ActionValue>.Output.self, in: BindingPhase.self) { difference in
            move(difference.sources, difference.destination)
        }
        Menu("Phase", systemImage: symbols.add.name) {
            ForEach(BindingPhase.allCases, id: \.self) { phase in
                Button(phase.title, systemImage: phase.symbol) {
                    selection = phase
                    position.scrollTo(id: phase, anchor: .top)
                }
            }
        }
    }
}

private struct PhaseEditor: View {
    let phase: BindingPhase
    let outputs: [TriggerBinding<ActionValue>.Output]
    @Binding var row: TriggerBinding<ActionValue>
    let isSelected: Bool
    let select: (BindingPhase) -> Void
    let insert: ([TriggerBinding<ActionValue>.Output], ReorderDifference<UUID, BindingPhase>.Destination) -> Void

    @Environment(Session.self) private var session
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        let state: (symbol: String, tone: SolvedColorScheme.Role, traits: AccessibilityTraits) = isSelected ? ("plus.circle.fill", .primary, .isSelected) : ("plus.circle", .secondary, [])
        VStack(spacing: spacing.item) {
            Button {
                select(phase)
            } label: {
                HStack {
                    Label(phase.title, systemImage: phase.symbol).fontWeight(.medium)
                    Spacer()
                    Image(systemName: state.symbol).accessibilityHidden(true)
                }.foregroundStyle(.theme(state.tone))
            }.buttonStyle(.menuRow(dismissesPanel: false)).accessibilityAddTraits(state.traits).help("Add actions to \(phase.title)")
            ForEach(outputs) { output in
                $row.outputs.element(id: output.id).map { value in
                    VStack(alignment: .leading, spacing: spacing.item) {
                        HStack {
                            OutputLabel(output: output).lineLimit(1)
                            Spacer()
                            Menu("Arrange output", systemImage: symbols.more.name) {
                                ReorderButtons(output.id)
                                Button("Remove output", systemImage: symbols.remove.name, role: .destructive) { row[output: output.id] = nil }
                            }.menuStyle(.accessory())
                        }
                        ActionEditor(action: value.action)
                        OutputOptions(output: value)
                    }.modifier(RowMetrics.detail).reorderItem(output.id).id(output.id)
                }
            }.reorderable(collectionID: phase)
            outputs.isEmpty ? Text("Choose an action or drop one here").foregroundStyle(.theme(.secondary)).modifier(RowMetrics.detail) : nil
        }.dropDestination(for: ActionValue.self, isEnabled: row.disposition == .run) { actions, drop in
            let destination = drop.reorderDestination(for: TriggerBinding<ActionValue>.Output.self, in: BindingPhase.self)?.position ?? .end
            let added = actions.map { TriggerBinding<ActionValue>.Output(phase: phase, action: $0) }
            insert(added, .init(position: destination, collectionID: phase))
        }
    }
}

private struct OutputOptions: View {
    @Binding var output: TriggerBinding<ActionValue>.Output

    var body: some View {
        HStack {
            output.phase.allowsLazy ? Toggle("Lazy", isOn: $output.lazy).help("Wait for another input before sending this action") : nil
            Toggle("Halt", isOn: $output.halt).help("Skip later actions in this phase when this action’s conditions match")
            output.phase.allowsRepeat ? Toggle("Repeat", isOn: $output.repeats).help("Repeat while the input stays down") : nil
            NumberField("Hold", value: $output.hold.units(of: .milliseconds(1)), scale: .durations(in: .milliseconds(1)), unit: Text("ms"))
        }.toggleStyle(.button)
        DisclosureGroup("Output options") {
            TabRow("Modifiers", Modifier.allCases.map { Identified($0, id: \.self) }, selection: .init($output.modifiers)) { PickerOption($0.id.symbol) }
            ConditionEditor(condition: $output.condition)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TriggerBinding { var outputsByPhase: OrderedDictionary<BindingPhase, [TriggerBinding<Action>.Output]> { OrderedDictionary(grouping: outputs, by: \.phase) } }
