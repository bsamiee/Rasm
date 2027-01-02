private import CasePathsCore
internal import Color
internal import CoreGraphics
private import Files
internal import Foundation
internal import InputMapping
internal import Interface
internal import Keyboard
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct BindingsHeader: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        HStack(spacing: spacing.sm) {
            RecordButton(target: .find)
            session.input.lastInput.map { input in
                TriggerLabel(trigger: input.trigger, modifiers: input.modifiers).padding(.horizontal, spacing.sm).padding(.vertical, spacing.xxs).background(.theme(.hover), in: .capsule)
            }
            Spacer()
            Group {
                Button("Timing", systemImage: "timer") { session.navigation.show(.timing) }.help("Timing and usage")
                Button("Event viewer", systemImage: "waveform.path.ecg") { session.navigation.present(.events) }.help("Event viewer")
            }.labelStyle(.iconOnly)
        }
    }
}

struct BindingsView: View {
    @Binding var scroll: ScrollPosition
    let phase: ScrollPhase

    @Environment(Session.self) private var session
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.theme.spacing) private var spacing
    @State private var editing: UUID?
    @State private var pending: UUID?

    var body: some View {
        @Bindable var store = session.store
        let rules = $store.snapshot.rules
        let gestures = session.input.unboundGestures.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        VStack(spacing: spacing.section) {
            VStack(spacing: spacing.section) { ForEach(rules) { $rule in RuleSection(rule: $rule, editing: $editing).reorderItem(rule.id).id(rule.id) }.reorderable() }.reorders(rules, id: \.id)
            gestures.isEmpty
                ? nil
                : PanelSection("macOS") {
                    ForEach(gestures, id: \.self) { gesture in
                        Button {
                            session.addBinding(gesture)
                        } label: {
                            HStack {
                                TriggerLabel(trigger: gesture)
                                Spacer()
                                Image(systemName: symbols.add.name).accessibilityLabel("Add binding")
                            }.foregroundStyle(.theme(.secondary))
                        }.buttonStyle(.menuRow(dismissesPanel: false)).help(gesture.settingsHint ?? Text(gesture.title))
                    }
                }
            PanelSection(rows: Theme.panel.menu.row) {
                HStack {
                    Button("New rule", systemImage: symbols.add.name) {
                        let rule = MappingRule<ActionValue>()
                        rules.wrappedValue.append(rule)
                        editing = rule.id
                    }
                    Spacer()
                    Button("Presets", systemImage: "square.grid.2x2") { session.navigation.show(.presets) }
                }
            }
        }.scrollTargetLayout().onChange(of: session.input.selectedRow, initial: true) { _, id in pending = id }.onChange(of: editing) { _, id in pending = id }.onChange(
            of: phase == .idle ? pending : nil
        ) { _, id in
            scroll = id.map { ScrollPosition(id: $0, anchor: $0 == editing ? .top : nil) } ?? scroll
            pending = phase == .idle ? nil : pending
        }
    }
}

struct TriggerLabel: View {
    let trigger: Trigger
    var modifiers: CGEventFlags = []

    var body: some View {
        HStack {
            modifiers.isEmpty ? nil : ShortcutBadge([modifiers.modifierSymbols])
            if trigger.isKeyboardKey { ShortcutBadge([trigger.title]) } else { Label(trigger.title, systemImage: trigger.symbol) }
        }.lineLimit(1)
    }
}

private struct RuleSection: View {
    @Binding var rule: MappingRule<ActionValue>
    @Binding var editing: UUID?

    @Environment(Session.self) private var session
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.theme.spacing) private var spacing
    @Environment(\.hairlineWidth) private var hairline

    var body: some View {
        let editable = editing == rule.id ? $rule : nil
        let rows = rule.bindings
        let layers = Set(
            rows.lazy.filter { $0.enabled && $0.disposition == .run }.flatMap(\.outputs).filter { $0.phase != .released }.compactMap(\.action.assignment).map { assignment in
                RuleCondition.variable(assignment.name, assignment.value)
            })
        let match = ConditionMatch(rule.condition, in: session.input)
        PanelSection(rows: Theme.panel.menu.row) {
            HStack {
                switch editable {
                case let edit?: EditableCell(Text("Rule name"), value: edit.name, rule: .nonEmpty()).fontWeight(.medium)
                case nil:
                    Button {
                        editing = rule.id
                    } label: {
                        (rule.name.isEmpty ? Text("Untitled rule") : Text(rule.name)).fontWeight(.medium).lineLimit(1)
                    }.buttonStyle(.plain).help("Name and conditions")
                }
                Spacer()
                rule.condition.isAlways ? nil : match.label.labelStyle(.iconOnly)
                rows.first { $0.trigger.leaves.contains(where: \.isKeyboardInput) }.map { _ in
                    let state: (tone: SolvedColorScheme.Role, help: Text) = session.keyboard.connected ? (.secondary, Text("Keyboard service connected")) : (.info, Text("Keyboard service inactive"))
                    return Button("Keyboard settings", systemImage: symbols.shortcuts.name) { session.navigation.show(.keyboards) }.labelStyle(.iconOnly).foregroundStyle(.theme(state.tone)).help(
                        state.help)
                }
                Toggle("Enable rule", isOn: $rule.enabled).labelsHidden()
            }
            editable.map { edit in
                Group {
                    ConditionEditor(condition: edit.condition).rowMetrics(.detail)
                    HStack {
                        Button("Delete rule", systemImage: symbols.delete.name, role: .destructive) {
                            session.store.snapshot[rule: rule.id] = nil
                            editing = nil
                        }
                        Spacer()
                        Button("Done") { editing = nil }
                    }.rowMetrics(.detail)
                }
            }
            VStack(spacing: 0) {
                ForEach($rule.bindings) { $row in
                    let layer = row.condition.leaves.first(where: layers.contains)
                    BindingRow(row: $row, isActive: rule.enabled && match != .waiting).padding(.leading, layer == nil ? 0 : spacing.xl).overlay(alignment: .leading) {
                        layer.map { _ in Rectangle().fill(.theme(.borderSubtle)).frame(width: hairline).padding(.leading, spacing.md) }
                    }.reorderItem(row.id).id(row.id)
                }.reorderable()
            }.reorders($rule.bindings, id: \.id).rowInsets(.all, 0)
            editable != nil || rows.isEmpty
                ? HStack {
                    TriggerMenu { trigger in
                        session.addBinding(trigger, to: rule.id)
                    } label: {
                        Label("Add trigger", systemImage: symbols.add.name)
                    }
                    RecordButton(target: .append(ruleID: rule.id))
                    Spacer()
                    Menu("Arrange rule", systemImage: "line.3.horizontal") { ReorderButtons(rule.id) }.menuStyle(.accessory())
                }.rowMetrics(.detail) : nil
        }.alignedColumns()
    }
}

private struct BindingRow: View {
    @Binding var row: TriggerBinding<ActionValue>
    let isActive: Bool

    @Environment(Session.self) private var session
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        let outputs = row.disposition == .run ? row.outputsByPhase : [:]
        let phases = outputs.keys
        let state: (selection: UUID?, badges: OrderedSet<BindingPhase>.SubSequence, detail: OrderedSet<BindingPhase>?, disclosure: Text) =
            session.input.selectedRow == row.id ? (nil, phases.prefix(0), phases, Text("Expanded")) : (row.id, phases.dropFirst(), nil, Text("Collapsed"))
        let match = ConditionMatch(row.condition, in: session.input)
        VStack(spacing: 0) {
            Button {
                session.input.selectedRow = state.selection
            } label: {
                HStack {
                    TriggerLabel(trigger: row.trigger, modifiers: row.required).alignedColumn(0, width: .shared()).help(row.trigger.settingsHint ?? Text(row.stage.hint))
                    result(outputs.values.first?.first)
                    row.enabled ? nil : Image(systemName: "pause.circle").accessibilityLabel("Binding disabled").help("Binding disabled")
                    row.condition.isAlways ? nil : match.label.labelStyle(.iconOnly)
                    Spacer(minLength: spacing.item)
                    ForEach(state.badges, id: \.self) { phase in Label(phase.title, systemImage: phase.symbol).labelStyle(.iconOnly).help(phase.title) }
                }.lineLimit(1).foregroundStyle(.theme(isActive && row.enabled && match != .waiting ? .primary : .muted))
            }.buttonStyle(.menuRow(dismissesPanel: false)).accessibilityValue(state.disclosure)
            state.detail.map { phases in
                VStack(spacing: 0) {
                    ForEach(phases, id: \.self) { phase in
                        let actions = outputs[phase] ?? []
                        Button {
                            session.navigation.present(.binding(row.id, phase: phase))
                        } label: {
                            HStack {
                                Label(phase.title, systemImage: phase.symbol).foregroundStyle(.theme(.secondary)).alignedColumn(0, width: .shared())
                                result(actions.first)
                                actions.count > 1 ? Text("\(actions.count - 1) more").foregroundStyle(.theme(.secondary)) : nil
                            }.lineLimit(1)
                        }.buttonStyle(.menuRow(dismissesPanel: false)).help(
                            actions.map { action in
                                let title = String(localized: session.title(for: action.action))
                                return action.modifiers.isEmpty ? title : String(localized: "\(action.modifiers.symbols) \(title)")
                            }.formatted(.list(type: .and)))
                    }
                    switch row.disposition {
                    case .run:
                        let available = BindingPhase.allCases.filter { !phases.contains($0) }
                        available.isEmpty
                            ? nil
                            : Menu("Phase", systemImage: symbols.add.name) {
                                ForEach(available, id: \.self) { phase in Button(phase.title, systemImage: phase.symbol) { session.navigation.present(.binding(row.id, phase: phase)) } }
                            }.foregroundStyle(.theme(.secondary)).modifier(RowMetrics.detail)
                    case .pass, .consume: Button("Edit binding") { session.navigation.present(.binding(row.id)) }.modifier(RowMetrics.detail)
                    }
                }
            }
        }.contextMenu {
            ReorderButtons(row.id)
            Button("Edit binding") { session.navigation.present(.binding(row.id)) }
            Toggle("Enabled", isOn: $row.enabled)
            Button("Delete", role: .destructive) { session.store.snapshot[binding: row.id] = nil }
        }
    }

    @ContentBuilder private func result(_ output: TriggerBinding<ActionValue>.Output?) -> some View {
        switch (row.disposition, output) {
        case (.run, let output?): OutputLabel(output: output)
        case (.run, nil): Text("Add action").foregroundStyle(.theme(.secondary))
        case (.pass, _), (.consume, _): Text(row.disposition.title)
        }
    }
}

struct OutputLabel: View {
    let output: TriggerBinding<ActionValue>.Output
    @Environment(Session.self) private var session

    var body: some View {
        let descriptor = output.action.descriptor
        let title = descriptor.name(session)
        HStack {
            output.modifiers.isEmpty ? nil : ShortcutBadge([output.modifiers.symbols])
            if descriptor.emitsKeys { ShortcutBadge([String(localized: title)]) } else { Label(title, systemImage: descriptor.symbol) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    fileprivate func addBinding(_ trigger: Trigger, to rule: UUID? = nil) {
        let row = TriggerBinding<ActionValue>(trigger: trigger)
        do throws(InputMappingError) {
            try store.snapshot.insert(row, into: rule)
            input.selectedRow = row.id
            navigation.present(.binding(row.id))
        } catch { report(error.message) }
    }
}

extension Trigger { fileprivate var settingsHint: Text? { self[case: \.gesture].map { $0.0.settingsHint(fingers: $0.fingers) } } }

extension ContactGesture {
    fileprivate func settingsHint(fingers: Int) -> Text {
        switch (self, fingers) {
        case (.tap, 1): Text("In System Settings, open Trackpad and choose Tap to click under Point & Click.")
        case (.force, _): Text("In System Settings, open Trackpad and choose Force Click and haptic feedback under Point & Click.")
        case (.click, 2), (.tap, 2): Text("In System Settings, open Trackpad and choose Secondary click under Point & Click.")
        case (.pinchIn, _), (.pinchOut, _): Text("In System Settings, open Trackpad and choose Zoom in or out under Scroll & Zoom.")
        case (.clockwise, _), (.counterclockwise, _): Text("In System Settings, open Trackpad and choose Rotate under Scroll & Zoom.")
        case (.swipeUp, _): Text("In System Settings, open Trackpad and choose Mission Control under More Gestures.")
        case (.swipeDown, _): Text("In System Settings, open Trackpad and choose App Exposé under More Gestures.")
        case (.swipeLeft, _), (.swipeRight, _): Text("In System Settings, open Trackpad and choose Swipe between pages or full-screen applications under More Gestures.")
        case (.rest, _), (.tap, _), (.click, _): Text("Open Trackpad in System Settings.")
        }
    }
}
