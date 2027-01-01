internal import AppKit
internal import CasePathsCore
internal import Color
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Pointer
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

enum ConditionMatch {
    case current
    case waiting
    case substitution

    init(_ condition: InputCondition, in input: InputSession) {
        switch condition {
        case .all(let conditions) where conditions.isEmpty: self = .current
        default:
            let matches = input.matches(condition)
            var alternate = input.context
            alternate.changed.toggle()
            self = condition.leaves.contains(.changed) && condition.matches(alternate) != matches ? .substitution : matches ? .current : .waiting
        }
    }

    var label: some View {
        let (title, symbol): (LocalizedStringResource, String) =
            switch self {
            case .current: ("Matches now", "checkmark.circle")
            case .waiting: ("Not matched", "circle.dotted")
            case .substitution: ("Depends on an earlier substitution", "arrow.triangle.branch")
            }
        return Label(title, systemImage: symbol).foregroundStyle(.theme(self == .current ? .accent : .secondary)).help(title)
    }
}

struct ConditionEditor: View {
    @Binding var condition: InputCondition
    var nested = false

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        VStack(alignment: .leading, spacing: spacing.item) {
            if !nested {
                HStack {
                    ConditionMatch(condition, in: session.input).label.textRole(.caption)
                    Spacer()
                    if condition != .all([]) {
                        Menu("Edit condition", systemImage: "ellipsis.circle") {
                            edits(for: $condition)
                            if condition.grouping == nil { Menu("Add condition", systemImage: "plus") { choices } }
                        }.labelStyle(.iconOnly).menuIndicator(.hidden)
                        Button("Clear") { condition = .all([]) }
                    }
                }
            }
            node
        }
    }

    @ContentBuilder private var node: some View {
        switch condition {
        case _ where condition.grouping != nil:
            VStack(alignment: .leading, spacing: spacing.item) {
                HStack {
                    Picker("Match", selection: $condition.group) {
                        Text("All of").tag(InputCondition.Group.allOf)
                        Text("Any of").tag(InputCondition.Group.anyOf)
                        Text("None of").tag(InputCondition.Group.noneOf)
                    }.labelsHidden().fixedSize()
                    Spacer()
                    Menu("Add condition", systemImage: "plus") { choices }.labelStyle(.iconOnly).menuIndicator(.hidden)
                }
                InputMembers(values: $condition.children) { child in
                    ConditionMatch(child.wrappedValue, in: session.input).label.labelStyle(.iconOnly)
                    ConditionEditor(condition: child, nested: true)
                } actions: { child in
                    edits(for: child)
                }
            }
        case .not:
            HStack {
                Text("Not")
                if let child = $condition[case: \.not] { ConditionEditor(condition: child, nested: true) }
            }
        default: leaf
        }
    }

    @ContentBuilder private func edits(for value: Binding<InputCondition>) -> some View {
        Button(value.wrappedValue.is(\.not) ? "Remove negation" : "Negate", systemImage: "exclamationmark") {
            let previous = value.wrappedValue
            value.wrappedValue = previous[case: \.not] ?? .not(previous)
        }
        Button("Group", systemImage: "square.stack") { value.wrappedValue = .all([value.wrappedValue]) }
    }

    @ContentBuilder private var choices: some View {
        Button("Application") { add(.application(session.input.context.application ?? "")) }
        Button("Window title") { add(.window(session.input.context.window ?? "")) }
        menu("Device", units, make: InputCondition.device)
        menu("Connected device", units, make: InputCondition.present)
        menu("Profile", profiles, make: InputCondition.profile)
        menu("Input source", sources, make: InputCondition.inputSource)
        menu("Display", displays, make: InputCondition.display)
        Button("Pointer region") { add(.region(session.input.context.region ?? .content)) }
        Button("Resting fingers") { add(.fingers(session.input.context.fingers)) }
        menu("Button held", MouseButton.available.map { ($0, InputTrigger.button($0).title) }, make: InputCondition.button)
        Menu("Variable") {
            Button("New variable") { add(.variable("", 1)) }
            ForEach(variables, id: \.self) { condition in if case .variable(let name, let value) = condition { Button("\(name) = \(value)") { add(condition) } } }
        }
        if let hours { Button("Hour") { add(.hour(hours)) } }
        Button("Changed by an earlier rule") { add(.changed) }
        Divider()
        Button("Group") { add(.all([])) }
    }

    private var variables: [InputCondition] {
        let live = session.input.context.variables.map { InputCondition.variable($0.key, $0.value) }
        let configured = session.store.preferences.bindings.rows.lazy.flatMap(\.outputs).compactMap(\.assignment)
        return Set(live).union(configured).sorted { lhs, rhs in
            switch (lhs, rhs) {
            case (.variable(let name, let value), .variable(let other, let target)): (name, value) < (other, target)
            default: false
            }
        }
    }

    private var hours: ClosedRange<Int>? { Calendar.autoupdatingCurrent.maximumRange(of: .hour).map(ClosedRange.init) }
    private var units: [(UUID, String)] { session.devices.all.map { ($0.id.rawValue, $0.name) } }
    private var profiles: [(UUID, String)] { session.store.preferences.profiles.named.map { ($0.id.rawValue, $0.name) } }
    private var sources: [(String, String)] { KeyboardLayout.InputSource.selectable.map { ($0.id, $0.localizedName ?? $0.id) } }
    private var displays: [(CGDirectDisplayID, String)] { NSScreen.screens.compactMap { screen in screen.displayID.map { ($0.rawValue, screen.localizedName) } } }

    private func menu<ID: Hashable & Sendable>(_ label: LocalizedStringResource, _ choices: [(ID, String)], make: @escaping (ID) -> InputCondition) -> some View {
        Menu(label) { ForEach(choices, id: \.0) { value, name in Button(name) { add(make(value)) } } }.disabled(choices.isEmpty)
    }

    @ContentBuilder private func picker<ID: Hashable & Sendable>(_ label: LocalizedStringResource, _ choices: [(ID, String)], selection: Binding<ID>?) -> some View {
        if let selected = selection {
            Picker(label, selection: selected) {
                ForEach(choices, id: \.0) { value, name in Text(name).tag(value) }
                if !choices.contains(where: { $0.0 == selected.wrappedValue }) { Text("Unavailable · \(String(describing: selected.wrappedValue))").tag(selected.wrappedValue) }
            }
        }
    }

    private func add(_ value: InputCondition) { condition.children.append(value) }

    @ContentBuilder private var leaf: some View {
        switch condition {
        case .application:
            ApplicationPicker(selection: Binding(get: { condition.application.flatMap { $0.isEmpty ? nil : $0 } }, set: { value in condition = value.map(InputCondition.application) ?? condition }))
        case .window:
            if let window = $condition[case: \.window] {
                TextField("Window title contains", text: window)
                if let title = session.input.context.window, !title.isEmpty, window.wrappedValue != title { Button("Use front window") { window.wrappedValue = title }.help(title) }
            }
        case .device: picker("Device", units, selection: $condition[case: \.device])
        case .present: picker("Connected", units, selection: $condition[case: \.present])
        case .profile: picker("Profile", profiles, selection: $condition[case: \.profile])
        case .inputSource: picker("Input source", sources, selection: $condition[case: \.inputSource])
        case .display: picker("Display", displays, selection: $condition[case: \.display])
        default: context
        }
    }

    @ContentBuilder private var context: some View {
        switch condition {
        case .variable(let name, _):
            if let variable = $condition[case: \.variable] {
                HStack {
                    TextField("Variable", text: variable.0)
                    Text("equals")
                    TextField("Value", value: variable.1, format: .number).monospacedDigit()
                    if !name.isEmpty {
                        let current = session.input.context.variables[name, default: 0]
                        Button("Use \(current)") { variable.1.wrappedValue = current }.help("Use the current value")
                    }
                }
            }
        case .region:
            if let region = $condition[case: \.region] {
                Picker("Pointer over", selection: region) {
                    Text("Title bar").tag(InputRegion.titleBar)
                    Text("Dock").tag(InputRegion.dock)
                    Text("Menu bar").tag(InputRegion.menuBar)
                    Text("Notch").tag(InputRegion.notch)
                    Text("Content").tag(InputRegion.content)
                }
            }
        case .button:
            if let button = $condition[case: \.button] {
                Picker("Held", selection: button) { ForEach(MouseButton.available, id: \.self) { value in Text(InputTrigger.button(value).title).tag(value) } }
            }
        case .hour: if let range = $condition[case: \.hour], let hours { HourRange(selection: range.hours, bounds: hours.hours, store: session.store) }
        case .fingers(let count): if let fingers = $condition[case: \.fingers] { Stepper("Resting fingers \(count)", value: fingers, in: 0...Int.max) }
        case .changed: Text("Changed by an earlier rule")
        default: EmptyView()
        }
    }
}

private struct HourRange: View {
    @Edited private var selection: ClosedRange<Double>
    let bounds: ClosedRange<Double>

    init(selection: Binding<ClosedRange<Double>>, bounds: ClosedRange<Double>, store: SettingsStore) {
        _selection = Edited(selection, onEditingChanged: store.editingChanged)
        self.bounds = bounds
    }

    var body: some View { ValueSlider("Hour", range: $selection, scale: .init(in: bounds, step: 1)).undoable(nil) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputOutput where Action == ActionValue {
    var assignment: InputCondition? {
        switch action {
        case .variable(let name, let value) where !name.isEmpty: .variable(name, value)
        default: nil
        }
    }
}

extension MouseButton { static let available = (0..<Mask.RawValue.bitWidth).compactMap(Self.init(rawValue:)) }

extension ClosedRange where Bound == Int {
    fileprivate var hours: ClosedRange<Double> {
        get { Double(lowerBound)...Double(upperBound) }
        set { self = Int(newValue.lowerBound.rounded())...Int(newValue.upperBound.rounded()) }
    }
}

extension InputCondition {
    fileprivate enum Group: Hashable { case allOf, anyOf, noneOf }

    fileprivate var grouping: (kind: Group, children: [Self])? {
        switch self {
        case .all(let values): (.allOf, values)
        case .any(let values): (.anyOf, values)
        case .not(.any(let values)): (.noneOf, values)
        default: nil
        }
    }

    fileprivate var group: Group {
        get { grouping?.kind ?? .allOf }
        set { self = newValue.joining(children) }
    }

    fileprivate var children: [Self] {
        get { grouping?.children ?? [self] }
        set { self = group.joining(newValue) }
    }
}

extension InputCondition.Group {
    fileprivate func joining(_ values: [InputCondition]) -> InputCondition {
        switch self {
        case .allOf: .all(values)
        case .anyOf: .any(values)
        case .noneOf: .not(.any(values))
        }
    }
}
