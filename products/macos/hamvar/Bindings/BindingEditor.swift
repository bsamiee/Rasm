internal import Color
internal import CoreTransferable
internal import Foundation
internal import InputMapping
internal import Interface
internal import Keyboard
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct BindingEditor: View {
    let id: UUID
    var phase: InputPhase? = nil

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var selection: InputPhase?
    @State private var inserted: UUID?

    var body: some View {
        @Bindable var store = session.store
        switch Binding($store.preferences.bindings[dynamicMember: \.[row: id]]) {
        case let row?:
            let binding = row.wrappedValue
            let active = selection ?? phase ?? binding.outputs.first?.phase ?? .pressed
            ScrollViewReader { proxy in
                HStack(alignment: .top, spacing: spacing.lg) {
                    ScrollView {
                        VStack(spacing: spacing.section) {
                            TriggerEditor(row: row)
                            if binding.disposition == .run {
                                actions(for: row, active: active)
                            } else {
                                Button("Run actions", systemImage: "play") { row.disposition.wrappedValue = .run }.help("Enable the saved outputs for this trigger")
                            }
                            PanelSection("When") { ConditionEditor(condition: row.condition).panelRow() }
                            TimingControls(session.store, row: row)
                            Button("Delete binding", systemImage: "trash", role: .destructive) {
                                session.navigation.dismiss()
                                session.removeBinding(id)
                            }
                        }
                    }.onChange(of: selection ?? phase, initial: true) { _, target in
                        switch target {
                        case let phase?: proxy.scrollTo(phase, anchor: .top)
                        case nil: break
                        }
                    }.onChange(of: inserted) { _, id in
                        switch id {
                        case let id?: proxy.scrollTo(id)
                        case nil: break
                        }
                    }
                    Divider()
                    ActionCatalog { action in
                        let output = InputOutput(phase: active, action: action)
                        row.wrappedValue.outputs.append(output)
                        inserted = output.id
                    }.disabled(binding.disposition != .run)
                }
            }
        case nil: ContentUnavailableView("Binding removed", systemImage: "keyboard")
        }
    }

    @ContentBuilder private func actions(for row: Binding<InputBinding<ActionValue>>, active: InputPhase) -> some View {
        let grouped = row.wrappedValue.outputsByPhase
        let columns = grouped.keys.union([active]).map { phase in BoardColumn(id: phase, title: "\(phase.title)", cards: grouped[phase] ?? []) }
        let board = Board(columns)
        let move: ([UUID], ReorderDifference<UUID, InputPhase>.Destination) -> Void = { ids, destination in
            row.wrappedValue.move(ids, to: destination)
            selection = destination.collectionID
        }
        VStack(spacing: spacing.section) {
            ForEach(columns) { column in PhaseEditor(phase: column.id, outputs: column.cards, row: row, selected: active == column.id) { selection = $0 }.id(column.id) }
        }.reorders(steps: { id in board?.steps(for: id, allows: { _, from, to in from == to }) ?? [] }, move: move).reorderContainer(for: InputOutput<ActionValue>.self, in: InputPhase.self) {
            difference in move(difference.sources, difference.destination)
        }
        Menu("Phase", systemImage: "plus") { ForEach(InputPhase.allCases, id: \.self) { phase in Button(phase.title, systemImage: phase.symbol) { selection = phase } } }
    }
}

private struct PhaseEditor: View {
    let phase: InputPhase
    let outputs: [InputOutput<ActionValue>]
    @Binding var row: InputBinding<ActionValue>
    let selected: Bool
    let select: (InputPhase) -> Void

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        PanelSection {
            Button {
                select(phase)
            } label: {
                HStack {
                    Label(phase.title, systemImage: phase.symbol).fontWeight(.medium)
                    Spacer()
                    Image(systemName: selected ? "plus.circle.fill" : "plus.circle").accessibilityHidden(true)
                }.foregroundStyle(.theme(selected ? .accent : .primary))
            }.buttonStyle(.menuRow(dismissesPanel: false)).accessibilityAddTraits(selected ? .isSelected : []).help("Add actions to \(phase.title)")
            VStack(spacing: spacing.item) {
                ForEach(outputs) { output in
                    if let value = Binding($row.outputs[dynamicMember: \.[existing: output.id]]) {
                        VStack(alignment: .leading, spacing: spacing.item) {
                            HStack {
                                Label(session.title(for: output.action), systemImage: output.action.symbol).lineLimit(1)
                                Spacer()
                                Menu("Arrange output", systemImage: "ellipsis.circle") {
                                    ReorderButtons(output.id)
                                    Menu("Move to phase", systemImage: "arrow.turn.up.right") {
                                        ForEach(InputPhase.allCases.filter { $0 != phase }, id: \.self) { destination in
                                            Button(destination.title, systemImage: destination.symbol) {
                                                row.move([output.id], to: .init(position: .end, collectionID: destination))
                                                select(destination)
                                            }
                                        }
                                    }
                                    Button("Remove output", systemImage: "minus.circle", role: .destructive) { row.outputs[existing: output.id] = nil }
                                }.menuIndicator(.hidden).labelStyle(.iconOnly)
                            }
                            ActionEditor(action: value.action)
                            OutputOptions(output: value)
                        }.panelRow(.detail).reorderItem(output.id).id(output.id)
                    }
                }.reorderable(collectionID: phase)
                if outputs.isEmpty { Text("Choose an action or drop one here").foregroundStyle(.theme(.secondary)).panelRow(.detail) }
            }.dropDestination(for: ActionValue.self, isEnabled: row.disposition == .run) { actions, drop in
                let index: Int? =
                    switch drop.reorderDestination(for: InputOutput<ActionValue>.self, in: InputPhase.self)?.position {
                    case .before(let id): row.outputs.firstIndex { $0.id == id && $0.phase == phase }
                    case .end, nil: nil
                    }
                row.outputs.insert(contentsOf: actions.map { InputOutput(phase: phase, action: $0) }, at: index ?? row.outputs.endIndex)
                select(phase)
            }
        }
    }
}

private struct OutputOptions: View {
    @Binding var output: InputOutput<ActionValue>

    var body: some View {
        DisclosureGroup("Output options") {
            if output.phase == .pressed { Toggle("Lazy", isOn: $output.lazy).help("Wait for another input before sending this action") }
            Toggle("Halt", isOn: $output.halt).help("Skip later actions in this phase when this action’s conditions match")
            if output.phase.canRepeat { Toggle("Repeat", isOn: $output.repeats).help("Repeat while the input stays down") }
            LabeledContent("Hold") {
                TextField("Milliseconds", value: $output.hold.milliseconds, format: .number).monospacedDigit()
                Text("ms")
            }
            LabeledContent("Modifiers") {
                ForEach(Modifier.allCases, id: \.self) { modifier in
                    Toggle(modifier.symbol, isOn: $output.modifiers[dynamicMember: \.[contains: modifier]]).toggleStyle(.button).accessibilityLabel(modifier.rawValue).help(modifier.rawValue)
                }
            }
            ConditionEditor(condition: $output.condition)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputPhase {
    fileprivate var canRepeat: Bool {
        switch self {
        case .pressed, .held, .doublePress: true
        default: false
        }
    }
}

extension InputOutput {
    fileprivate consuming func moved(to destination: InputPhase) -> Self {
        phase = destination
        lazy = destination == .pressed && lazy
        repeats = destination.canRepeat && repeats
        return self
    }
}

extension InputBinding {
    fileprivate mutating func move(_ ids: [UUID], to destination: ReorderDifference<UUID, InputPhase>.Destination) {
        let original = outputs
        let phase = destination.collectionID
        let moved = Set(ids)
        let current = original.filter { $0.phase == phase || moved.contains($0.id) }
        outputs =
            current.moving(ids, to: destination).map { reordered in
                let actions = reordered.lazy.map { output in output.phase == phase ? output : output.moved(to: phase) }
                let replacement = Dictionary(zip(current.lazy.map(\.id), actions), uniquingKeysWith: { first, _ in first })
                return original.map { replacement[$0.id] ?? $0 }
            } ?? original
    }
}

extension Duration {
    nonisolated init?(milliseconds value: Double) {
        let units = (value * Double(Duration.milliseconds(1).attoseconds)).rounded()
        switch Int128(exactly: units) {
        case let count?: self.init(attoseconds: max(.zero, count))
        case nil: return nil
        }
    }

    nonisolated var milliseconds: Double {
        get { self / .milliseconds(1) }
        set { self = Duration(milliseconds: newValue) ?? self }
    }
}
