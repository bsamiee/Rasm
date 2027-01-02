internal import AppKit
internal import CasePathsCore
internal import Color
private import Containers
internal import CoreGraphics
internal import Desktop
private import Files
internal import Foundation
private import Host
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

    init(_ condition: RuleCondition, in input: InputSession) {
        var alternate = input.context
        let matches = condition.matches(alternate)
        alternate.isChanged.toggle()
        switch (condition.leaves.contains(.changed), matches) {
        case (true, _) where condition.matches(alternate) != matches: self = .substitution
        case (_, true): self = .current
        case (_, false): self = .waiting
        }
    }

    var label: some View {
        let (title, symbol): (LocalizedStringResource, String) =
            switch self {
            case .current: ("Matches now", "checkmark.circle")
            case .waiting: ("Not matched", "circle.dotted")
            case .substitution: ("Depends on an earlier substitution", "arrow.triangle.branch")
            }
        return Label(title, systemImage: symbol).foregroundStyle(.theme(self == .current ? .primary : .secondary)).help(title)
    }
}

struct ConditionEditor: View {
    @Binding var condition: RuleCondition

    @Environment(Session.self) private var session
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        VStack(alignment: .leading, spacing: spacing.item) {
            HStack {
                ConditionMatch(condition, in: session.input).label.textRole(.caption)
                Spacer()
                condition.isAlways
                    ? nil
                    : Group {
                        Menu("Edit condition", systemImage: symbols.more.name) { ConditionNode.edits(for: $condition) }.menuStyle(.accessory())
                        Button("Clear") { condition = .always }
                    }
            }
            ConditionNode(condition: $condition)
        }
    }
}

private struct ConditionNode: View {
    private enum Draft {
        case application
        case variable
        case expression
        case window
    }

    private struct Choice<ID: Hashable & Sendable>: Identifiable {
        let id: ID
        let name: String
    }

    @Binding var condition: RuleCondition
    @Environment(Session.self) private var session
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.theme.spacing) private var spacing
    @Environment(\.hairlineWidth) private var hairline
    @State private var draft: Draft?
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: spacing.item) {
            let grouping = condition.grouping
            HStack {
                grouping.map { _ in Picker("Match", selection: $condition.group) { ForEach(RuleCondition.Group.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().fixedSize() }
                Spacer()
                Menu("Add condition", systemImage: symbols.add.name) { choices }.menuStyle(.accessory())
            }
            draft.map(entry)
            switch grouping {
            case .some:
                ReorderableList(values: $condition.children) { child in
                    ConditionMatch(child.wrappedValue, in: session.input).label.labelStyle(.iconOnly)
                    ConditionNode(condition: child)
                } actions: { child in
                    Self.edits(for: child)
                }.padding(.leading, spacing.sm).overlay(alignment: .leading) { Rectangle().fill(.theme(.borderSubtle)).frame(width: hairline) }
            case nil:
                $condition[case: \.not].map { child in
                    HStack {
                        Text("Not")
                        ConditionNode(condition: child)
                    }
                }
            }
            $condition[case: \.application].map { ApplicationPicker(selection: .init($0)) }
            $condition[case: \.window].map { window in
                VStack {
                    EditableCell(Text("Window title contains"), value: window, rule: .nonEmpty())
                    session.input.context.window.map { title in title.isEmpty || window.wrappedValue == title ? nil : Button("Use front window") { window.wrappedValue = title }.help(title) }
                }
            }
            picker("Device", units, selection: $condition[case: \.device])
            picker("Connected", units, selection: $condition[case: \.present])
            picker("Profile", profiles, selection: $condition[case: \.profile])
            picker("Input source", sources, selection: $condition[case: \.inputSource])
            picker("Display", displays, selection: $condition[case: \.display])
            picker("Keyboard layout", layouts, selection: $condition[case: \.keyboardType])
            $condition[case: \.variable].map { variable in
                let current = session.input.context[variable: variable.0.wrappedValue] ?? 0
                return HStack {
                    EditableCell(Text("Variable"), value: variable.0, rule: .nonEmpty())
                    VariableValueEditor(value: variable.1)
                    Button("Use \(current.description)") { variable.1.wrappedValue = current }.help("Use the current value")
                }
            }
            $condition[case: \.expression].map { RuleExpressionEditor(expression: $0) }
            $condition[case: \.region].map { region in Picker("Pointer over", selection: region) { ForEach(WindowRegion.allCases, id: \.self) { Text($0.title).tag($0) } } }
            picker("Held", buttons, selection: $condition[case: \.button])
            $condition[case: \.hour].map { range in
                let edit = EditSession(range.hours, onEditingChanged: session.store.editing)
                return hours.map { domain in ValueSlider("Hour", selection: .range(edit), scale: .init(in: domain.hours, step: 1)).undoable(nil) }
            }
            $condition[case: \.fingers].map { NumberField("Resting fingers", value: $0.real, scale: .init(in: 0 ... .infinity, step: 1), showsStepper: true) }
            $condition[case: \.changed].map { _ in Text("Changed by an earlier rule") }
        }
    }

    @ContentBuilder static func edits(for value: Binding<RuleCondition>) -> some View {
        let title: LocalizedStringResource = value.wrappedValue.is(\.not) ? "Remove negation" : "Negate"
        Button(title, systemImage: "exclamationmark") { value.wrappedValue = value.wrappedValue.negated }
        Button("Group", systemImage: "square.stack") { value.wrappedValue = .all([value.wrappedValue]) }
    }

    @ContentBuilder private func entry(_ kind: Draft) -> some View {
        HStack {
            switch kind {
            case .application: ApplicationPicker(selection: .init(onSelect: { add(.application($0)) }))
            case .variable: entry("Variable") { .variable($0, session.input.context.variables[$0, default: 1]) }
            case .window: entry("Window title contains", make: RuleCondition.window)
            case .expression: entry("Expression") { .expression(try RuleExpression($0)) }
            }
            Button("Cancel") { draft = nil }
        }
    }

    @ContentBuilder private func entry(_ label: LocalizedStringResource, make: @escaping (String) throws(any Error) -> RuleCondition) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        TextField(label, text: $text)
        Button("Add") { do { try add(make(trimmed)) } catch { session.report(error) } }.disabled(trimmed.isEmpty)
    }

    @ContentBuilder private var choices: some View {
        let context = session.input.context
        Button("Application") { draft = .application }
        Button("Window title") { (draft, text) = (.window, context.window ?? "") }
        menu("Device", units, make: RuleCondition.device)
        menu("Connected device", units, make: RuleCondition.present)
        menu("Profile", profiles, make: RuleCondition.profile)
        menu("Input source", sources, make: RuleCondition.inputSource)
        menu("Keyboard layout", layouts, make: RuleCondition.keyboardType)
        menu("Display", displays, make: RuleCondition.display)
        Button("Pointer region") { add(.region(context.region ?? .content)) }
        Button("Resting fingers") { add(.fingers(context.fingers)) }
        menu("Button held", buttons, make: RuleCondition.button)
        Menu("Variable") {
            Button("New variable") { (draft, text) = (.variable, "") }
            let configured = session.store.snapshot.bindings.flatMap(\.outputs).compactMap(\.action.assignment)
            let assignments = configured + context.variables.map { (name: $0.key, value: $0.value) }
            ForEach(Dictionary(grouping: assignments, by: \.name).sorted(by: { $0.key < $1.key }), id: \.key) { name, pairs in
                ForEach(Set(pairs.map(\.value)).sorted(), id: \.self) { value in Button("\(name) equals \(value.description)") { add(.variable(name, value)) } }
            }
        }
        Button("Expression") { (draft, text) = (.expression, "") }
        hours.map { hours in Button("Hour") { add(.hour(hours)) } }
        Button("Changed by an earlier rule") { add(.changed) }
        Divider()
        Button("Group") { add(.always) }
    }

    private var hours: ClosedRange<Int>? { Calendar.autoupdatingCurrent.maximumRange(of: .hour).map(ClosedRange.init) }
    private var layouts: [Choice<KeyboardReport.StandardType>] { KeyboardReport.StandardType.allCases.map { Choice(id: $0, name: String(localized: $0.title)) } }
    private var units: [Choice<UUID>] { session.devices.all.map { Choice(id: $0.id.rawValue, name: $0.name) } }
    private var profiles: [Choice<UUID>] { session.store.profiles.named.map { Choice(id: $0.id.rawValue, name: $0.name) } }
    private var sources: [Choice<String>] { KeyboardLayout.InputSource.selectable.map { Choice(id: $0.id, name: $0.localizedName ?? String(localized: "Unnamed input source")) } }
    private var displays: [Choice<CGDirectDisplayID>] { NSScreen.screens.compactMap { screen in screen.displayID.map { Choice(id: $0.rawValue, name: screen.localizedName) } } }
    private var buttons: [Choice<MouseButton>] { MouseButton.quartzButtons.map { Choice(id: $0, name: Trigger.button($0).title) } }

    private func menu<ID>(_ label: LocalizedStringResource, _ choices: [Choice<ID>], make: @escaping (ID) -> RuleCondition) -> some View {
        Menu(label) { ForEach(choices) { choice in Button(choice.name) { add(make(choice.id)) } } }.disabled(choices.isEmpty)
    }

    @ContentBuilder private func picker<ID>(_ label: LocalizedStringResource, _ choices: @autoclosure () -> [Choice<ID>], selection: Binding<ID>?) -> some View {
        selection.map { selection in SearchPicker(label, choices(), selection: .init(selection), prompt: "Unavailable") { PickerOption($0.name) } }
    }

    private func add(_ value: RuleCondition) {
        draft = nil
        condition.children.append(value)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ClosedRange where Bound == Int {
    fileprivate var hours: ClosedRange<Double> {
        get { Double(lowerBound)...Double(upperBound) }
        set { self = Int(newValue.lowerBound.rounded())...Int(newValue.upperBound.rounded()) }
    }
}
