private import AppKit
internal import Color
internal import CoreGraphics
private import Desktop
internal import Foundation
internal import InputMapping
internal import Interface
internal import Keyboard
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct BindingsView: View {
    private enum Destination: Equatable {
        case row(UUID)
        case rule(UUID)
    }

    let scroll: ScrollViewProxy
    let phase: ScrollPhase

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var editing: UUID?
    @State private var pending: Destination?

    private var destination: Destination? { phase == .idle ? pending : nil }

    var body: some View {
        @Bindable var store = session.store
        let input = session.input
        let rules = store.preferences.bindings.rules
        VStack(spacing: spacing.section) {
            HStack {
                RecordButton(target: .find)
                if let input = input.lastInput { Label(input.modifiers.bindingSymbols + input.trigger.title, systemImage: input.trigger.symbol).lineLimit(1).foregroundStyle(.theme(.secondary)) }
                Spacer()
                Group {
                    Button("Timing", systemImage: "timer") { session.navigation.show(.timing) }.help("Timing and usage")
                    Button("Event viewer", systemImage: "list.bullet.rectangle") { session.navigation.present(.events) }.help("Event viewer")
                }.labelStyle(.iconOnly)
            }
            VStack(spacing: spacing.section) {
                ForEach(rules) { rule in
                    if let value = Binding($store.preferences.bindings.rules[dynamicMember: \.[existing: rule.id]]) { RuleSection(rule: value, editing: $editing).reorderItem(rule.id).id(rule.id) }
                }.reorderable()
            }.reorders(rules) { ids, destination in
                let current = store.preferences.bindings.rules
                store.preferences.bindings.rules = current.moving(ids, to: destination) ?? current
            }
            inherited
            HStack {
                Button("New rule", systemImage: "plus") {
                    let rule = InputRule<ActionValue>(name: "")
                    store.preferences.bindings.rules.append(rule)
                    editing = rule.id
                }
                Spacer()
                Button("Presets", systemImage: "square.grid.2x2") { session.navigation.show(.presets) }
            }
        }.onChange(of: input.selectedRow, initial: true) { _, row in pending = row.map(Destination.row) }.onChange(of: editing) { _, rule in pending = rule.map(Destination.rule) }.onChange(
            of: destination
        ) {
            switch destination {
            case .row(let id): scroll.scrollTo(id)
            case .rule(let id): scroll.scrollTo(id, anchor: .top)
            case nil: return
            }
            pending = nil
        }
    }

    @ContentBuilder private var inherited: some View {
        let gestures = session.input.unboundGestures.triggersByTitle
        if !gestures.isEmpty {
            PanelSection("macOS") {
                ForEach(gestures, id: \.trigger) { gesture, title in
                    Button {
                        session.addBinding(gesture)
                    } label: {
                        HStack {
                            Label(title, systemImage: gesture.symbol)
                            Spacer()
                            Text("Inherited")
                            Image(systemName: "plus").accessibilityLabel("Add binding")
                        }.foregroundStyle(.theme(.secondary))
                    }.buttonStyle(.menuRow(dismissesPanel: false)).help(gesture.settingsHint ?? title)
                }
            }
        }
    }
}

struct RecordButton: View {
    let target: RecordingTarget

    @Environment(Session.self) private var session
    @Environment(\.windowObserver) private var window
    @State private var request: UUID?

    private var compound: InputTrigger? {
        switch target {
        case .member(_, let original, _): original
        default: nil
        }
    }

    var body: some View {
        let input = session.input
        let active = input.recording == request ? request : nil
        let listening = active != nil
        let hint: LocalizedStringResource =
            switch target {
            case .find: "Perform an input to find its binding or create one"
            case .replace: "Replace the entire trigger and its required modifiers with the next input"
            case .member: "Replace only this input in the chord or sequence"
            case .append: "Add a binding to this rule using the next input"
            case .macro: "Record a trigger for this macro or open the binding that already uses it"
            }
        Button(listening ? "Stop" : "Record", systemImage: listening ? "stop.circle.fill" : "record.circle") {
            switch active {
            case .some: stop()
            case nil: request = input.record(target)
            }
        }.foregroundStyle(.theme(listening ? .info : .primary)).help(listening ? "Perform a trigger, including Escape, or press Stop" : hint).background {
            if let active, let window, window.visibility.isEffectivelyVisible {
                let panel = window.frame
                GeometryReader { geometry in
                    let viewport = geometry.bounds(of: .scrollView) ?? .infinite
                    SwiftUI.Color.clear.windowAnchor { view, host in
                        let visible = view.visibleRect.intersection(viewport)
                        let frame = visible.isEmpty ? nil : host?.convertToScreen(view.convert(visible, to: nil)).intersection(panel)
                        input.router.placeStop(frame?.applying(.quartzToAppKit), for: active)
                    }
                }.allowsHitTesting(false)
            }
        }.onChange(of: compound, stop).onDisappear(perform: stop)
    }

    private func stop() {
        switch session.input.recording {
        case let id? where id == request: session.input.stopRecording()
        default: break
        }
    }
}

extension Session {
    fileprivate func addBinding(_ trigger: InputTrigger, to rule: UUID? = nil) {
        switch store.preferences.bindings.add(InputBinding(trigger: trigger), to: rule) {
        case let id?:
            input.selectedRow = id
            navigation.present(.binding(id))
        case nil: report("The rule was removed before the binding could be added.")
        }
    }

    func removeBinding(_ id: UUID) {
        switch input.selectedRow {
        case id: input.selectedRow = nil
        default: break
        }
        store.preferences.bindings[row: id] = nil
    }
}

private struct RuleSection: View {
    @Binding var rule: InputRule<ActionValue>
    @Binding var editing: UUID?

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @FocusState private var naming: Bool

    var body: some View {
        let editingRule = editing == rule.id
        let rows = rule.rows
        let layers = Set(rows.lazy.filter { $0.enabled && $0.disposition == .run }.flatMap(\.outputs).filter { $0.phase != .released }.compactMap(\.assignment))
        let match = ConditionMatch(rule.condition, in: session.input)
        PanelSection {
            HStack {
                if editingRule {
                    TextField("Rule name", text: $rule.name).focused($naming).onAppear { naming = true }.onSubmit { editing = nil }
                } else {
                    Text(rule.name.isEmpty ? "Untitled rule" : rule.name).fontWeight(.medium).lineLimit(1)
                }
                Spacer()
                if rule.condition != .all([]) { match.label.labelStyle(.iconOnly) }
                if rows.contains(where: \.trigger.usesKeyboardService) {
                    let routed = session.store.preferences.keyboard.remap && session.keyboard.connected && !session.access.keyboardBusy
                    Button("Keyboard settings", systemImage: "keyboard") { session.navigation.show(.keyboards) }.labelStyle(.iconOnly).foregroundStyle(.theme(routed ? .secondary : .info)).help(
                        routed ? "Keyboard service connected" : "Keyboard service inactive")
                }
                Button("Edit rule", systemImage: rule.condition == .all([]) ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill") { editing = editingRule ? nil : rule.id }
                    .labelStyle(.iconOnly).help("Name and conditions")
                Toggle("Enable rule", isOn: $rule.enabled).labelsHidden()
            }.panelRow()
            if editingRule {
                ConditionEditor(condition: $rule.condition).panelRow(.detail)
                HStack {
                    Button("Delete rule", systemImage: "trash", role: .destructive) {
                        let id = rule.id
                        let input = session.input
                        input.selectedRow = rows.contains { $0.id == input.selectedRow } ? nil : input.selectedRow
                        session.store.preferences.bindings.rules[existing: id] = nil
                        editing = nil
                    }
                    Spacer()
                    Button("Done") { editing = nil }
                }.panelRow(.detail)
            }
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    let dependent = !layers.isEmpty && row.condition.leaves.contains(where: layers.contains)
                    BindingRow(row: row, enabled: rule.enabled && match != .waiting).padding(.leading, dependent ? spacing.xl : 0).reorderItem(row.id).id(row.id)
                }.reorderable()
            }.reorders(rows) { ids, destination in
                let current = rule.rows
                rule.rows = current.moving(ids, to: destination) ?? current
            }
            if editingRule || rows.isEmpty {
                HStack {
                    TriggerMenu { trigger in
                        session.addBinding(trigger, to: rule.id)
                    } label: {
                        Label("Add trigger", systemImage: "plus")
                    }
                    RecordButton(target: .append(ruleID: rule.id))
                    Spacer()
                    Menu("Arrange rule", systemImage: "line.3.horizontal") { ReorderButtons(rule.id) }.labelStyle(.iconOnly).menuIndicator(.hidden)
                }.panelRow(.detail)
            }
        }.alignedColumns()
    }
}

private struct BindingRow: View {
    let row: InputBinding<ActionValue>
    let enabled: Bool

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        let open = session.input.selectedRow == row.id
        let outputs = row.disposition == .run ? row.outputsByPhase : [:]
        let phases = outputs.keys
        let match = ConditionMatch(row.condition, in: session.input)
        let active = Binding(get: { row.enabled }, set: { session.store.preferences.bindings[row: row.id]?.enabled = $0 })
        VStack(spacing: 0) {
            Button {
                session.input.selectedRow = open ? nil : row.id
            } label: {
                HStack {
                    Label(row.title, systemImage: row.trigger.symbol).alignedColumn(0, width: .shared()).help(row.trigger.settingsHint ?? row.stage.hint)
                    result(outputs.values.first?.first)
                    if !row.enabled { Image(systemName: "pause.circle").accessibilityLabel("Binding disabled").help("Binding disabled") }
                    if row.condition != .all([]) { match.label.labelStyle(.iconOnly) }
                    Spacer(minLength: spacing.item)
                    if open {
                        Image(systemName: "chevron.up").foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
                    } else {
                        ForEach(phases.dropFirst(), id: \.self) { phase in Label(phase.title, systemImage: phase.symbol).labelStyle(.iconOnly).help(phase.title) }
                    }
                }.lineLimit(1).foregroundStyle(.theme(enabled && row.enabled && match != .waiting ? .primary : .muted))
            }.buttonStyle(.menuRow(dismissesPanel: false)).accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
            if open {
                ForEach(phases, id: \.self) { phase in
                    let actions = outputs[phase] ?? []
                    Button {
                        session.navigation.present(.binding(row.id, phase: phase))
                    } label: {
                        HStack {
                            Label(phase.title, systemImage: phase.symbol).foregroundStyle(.theme(.secondary)).alignedColumn(0, width: .shared())
                            result(actions.first)
                            if actions.count > 1 { Text("+\(actions.count - 1)").foregroundStyle(.theme(.secondary)) }
                        }.lineLimit(1)
                    }.buttonStyle(.menuRow(dismissesPanel: false)).help(actions.map { $0.modifiers.symbols + session.title(for: $0.action) }.joined(separator: " → "))
                }
                HStack {
                    Button("Edit", systemImage: "slider.horizontal.3") { session.navigation.present(.binding(row.id)) }
                    if row.disposition == .run, phases.count < InputPhase.allCases.count {
                        Menu("Phase", systemImage: "plus") {
                            ForEach(InputPhase.allCases.filter { !phases.contains($0) }, id: \.self) { phase in
                                Button(phase.title, systemImage: phase.symbol) { session.navigation.present(.binding(row.id, phase: phase)) }
                            }
                        }
                    }
                    Spacer()
                    Menu("Arrange", systemImage: "line.3.horizontal") { ReorderButtons(row.id) }.menuIndicator(.hidden).labelStyle(.iconOnly)
                    Toggle("Enable binding", isOn: active).labelsHidden()
                }.panelRow(.detail)
            }
        }.background(open ? AnyShapeStyle(.theme(.selected)) : AnyShapeStyle(SwiftUI.Color.clear)).contextMenu {
            Button("Edit binding") { session.navigation.present(.binding(row.id)) }
            Toggle("Enabled", isOn: active)
            Button("Delete", role: .destructive) { session.removeBinding(row.id) }
        }
    }

    @ContentBuilder private func result(_ output: InputOutput<ActionValue>?) -> some View {
        switch (row.disposition, output) {
        case (.run, let output?): Label(output.modifiers.symbols + session.title(for: output.action), systemImage: output.action.symbol)
        case (.run, nil): Text("Add action").foregroundStyle(.theme(.secondary))
        case (.pass, _): Text("Pass through")
        case (.consume, _): Text("Block")
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array where Element: Identifiable, Element.ID == UUID {
    subscript(existing id: UUID) -> Element? {
        get { first { $0.id == id } }
        set {
            switch (firstIndex { $0.id == id }, newValue) {
            case (let index?, let value?): self[index] = value
            case (let index?, nil): remove(at: index)
            case (nil, _): break
            }
        }
    }
}

extension InputStage {
    var hint: String {
        switch self {
        case .substitution: "The first immediate Pressed action can substitute a HID usage or mouse click before rules run"
        case .rule: "Rules run after substitutions and before function keys"
        case .function: "Function keys run after rules"
        }
    }
}

extension InputTrigger {
    fileprivate var settingsHint: String? {
        switch self {
        case .gesture(.tap, 1): "System Settings → Trackpad → Point & Click → Tap to click"
        case .gesture(.force, _): "System Settings → Trackpad → Point & Click → Force Click and haptic feedback"
        case .gesture(.click, 2), .gesture(.tap, 2): "System Settings → Trackpad → Point & Click → Secondary click"
        case .gesture(.pinchIn, _), .gesture(.pinchOut, _): "System Settings → Trackpad → Scroll & Zoom → Zoom in or out"
        case .gesture(.clockwise, _), .gesture(.counterclockwise, _): "System Settings → Trackpad → Scroll & Zoom → Rotate"
        case .gesture(.swipeUp, _): "System Settings → Trackpad → More Gestures → Mission Control"
        case .gesture(.swipeDown, _): "System Settings → Trackpad → More Gestures → App Exposé"
        case .gesture(.swipeLeft, _), .gesture(.swipeRight, _): "System Settings → Trackpad → More Gestures → Swipe between pages or full-screen applications"
        case .gesture: "System Settings → Trackpad"
        default: nil
        }
    }
}
