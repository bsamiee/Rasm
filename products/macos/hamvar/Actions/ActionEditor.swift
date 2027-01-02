internal import Applications
internal import CasePaths
internal import CoreHID
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Pointer
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

struct ActionEditor: View {
    @Binding var action: ActionValue
    var excluding: Set<UUID> = []
    @Environment(Session.self) var session
    @State private var isImporting = false
    @State private var shortcuts: [String] = []

    var body: some View { ActionValue.catalog.edit(self) }

    func text<Tag>(_ value: Binding<Tagged<Tag, String>?>) -> some View { TextField(action.descriptor.kind.title, text: value.rawValue[omitting: ""], axis: .vertical) }

    func shortcut(_ name: Binding<Tagged<Applications.Shortcuts, String>?>) -> some View {
        TextField("Shortcut", text: name.rawValue[omitting: ""]).textInputSuggestions(shortcuts, id: \.self) { Text(verbatim: $0).textInputCompletion($0) }.task {
            do { shortcuts = try await session.shortcuts.names() } catch { session.report(error) }
        }
    }

    func file(_ url: Binding<URL?>) -> some View {
        Button {
            isImporting = true
        } label: {
            Label {
                url.wrappedValue.map { Text(verbatim: $0.lastPathComponent) } ?? Text("Choose file…")
            } icon: {
                Image(systemName: "folder")
            }
        }.fileImporter(isPresented: $isImporting, allowedContentTypes: [.item]) { chosen in do { url.wrappedValue = try chosen.get() } catch { session.report(error) } }
    }

    func modifiers(_ flags: Binding<Set<Modifier>>) -> some View {
        TabRow("Modifiers", Modifier.allCases.map { Identified($0, id: \.self) }, selection: .init(flags)) { PickerOption($0.value.symbol) }.buttonSizing(.fitted)
    }

    @ViewBuilder func usage(_ code: Binding<(page: UInt16, usage: UInt16)>) -> some View {
        let choice = Binding<UsageName?>(get: { UsageName(HIDUsage(page: code.wrappedValue.page, usage: code.wrappedValue.usage)) }, set: { $0.map { code.wrappedValue = ($0.page.code, $0.usage) } })
        SearchPicker("Key", Self.usages, selection: .init(choice), prompt: "Custom usage") { item in
            PickerOption(item.value.name ?? Trigger(item.value.hid).title, keywords: [item.value.page.rawValue])
        }
        NumberFields(("Page", code.page), ("Usage", code.usage), format: .number.grouping(.never))
    }

    private static let usages = Set(UsageName.Page.allCases.filter { $0 != .button }.flatMap { $0.names.values }).sorted { ($0.name ?? "") < ($1.name ?? "") }.map { Identified($0, id: \.self) }

    func button(_ click: Binding<(MouseButton, count: Int)>) -> some View {
        HStack {
            buttons("Button", selection: .init(click.0), including: [click.0.wrappedValue], quartzOnly: click.count.wrappedValue > 1)
            Stepper("Clicks \(click.count.wrappedValue)", value: click.count, in: 1...Int.max).disabled(click.0.wrappedValue.cgMouseButton == nil)
        }
    }

    func delta(_ value: Binding<SIMD2<Double>>, _ x: LocalizedStringResource = "Horizontal", _ y: LocalizedStringResource = "Vertical") -> some View {
        NumberFields((x, value.x), (y, value.y), format: .number)
    }

    func device(_ id: Binding<Device.ID>) -> some View {
        SearchPicker("Device", session.devices.all.elements.filter { $0.canToggleConnection || $0.id == id.wrappedValue }, selection: .init(id), prompt: "Missing device") { PickerOption($0.name) }
    }

    @ViewBuilder func assignment(_ value: Binding<VariableAssignment>) -> some View {
        TextField("Variable", text: value.name).textInputSuggestions(session.input.context.variables.keys.sorted(), id: \.self) { Text(verbatim: $0).textInputCompletion($0) }
        MutationField(title: "On press", value: value.down)
        optional("On release", value.up, initial: .unset) { MutationField(title: "On release", value: $0) }
    }

    static func choice<Value: Hashable>(_ title: LocalizedStringResource, _ selection: Binding<Value>, _ options: (Value, LocalizedStringResource)...) -> some View {
        Picker(title, selection: selection) { ForEach(options, id: \.0) { value, label in Text(label).tag(value) } }
    }

    @ViewBuilder func optional<Value, Row: View>(_ title: LocalizedStringResource, _ selection: Binding<Value?>, initial: Value, @ViewBuilder content: (Binding<Value>) -> Row) -> some View {
        Toggle(title, isOn: selection.isPresent(or: initial))
        Binding(selection).map(content)
    }

    @ViewBuilder private static func rows<Value: Hashable & Sendable, Row: View>(
        _ title: LocalizedStringResource, _ values: Binding<[Value]>, adding initial: Value, @ViewBuilder content: @escaping (Binding<Value>) -> Row
    ) -> some View {
        ReorderableList(values: values) { value in content(value) }
        Button(title, systemImage: "plus") { values.wrappedValue.append(initial) }
    }

    private struct MutationField: View {
        let title: LocalizedStringResource
        @Binding var value: VariableAssignment.Mutation

        var body: some View {
            ActionEditor.choice(
                title, $value, (.set(value[case: \.set] ?? 1), "Set"), (.expression(value[case: \.expression] ?? RuleExpression(constant: 0)), "Expression"),
                (.sequence(value[case: \.sequence] ?? [value]), "Sequence"), (.unchanged, "Unchanged"), (.unset, "Unset"))
            $value[case: \.set].map { VariableValueEditor(value: $0) }
            $value[case: \.expression].map { RuleExpressionEditor(expression: $0) }
            $value[case: \.sequence].map { edits in ActionEditor.rows("Add change", edits, adding: .set(1)) { MutationField(title: "Change", value: $0) } }
        }
    }

    @ViewBuilder func sticky(_ value: Binding<ActionValue.StickyKey>) -> some View {
        let keys = Set(UsageName.Flag.names.values).filter { key in
            switch key {
            case .capsLock, .modifier(.function, .any), .modifier(_, .left), .modifier(_, .right): true
            case .any, .modifier(_, .any): false
            }
        }
        Picker("Key", selection: value.key) { ForEach(keys.sorted { ($0.name ?? "") < ($1.name ?? "") }, id: \.self) { key in Text(verbatim: key.name ?? "").tag(key) } }
        Self.choice("Change", value.change, (.on, "On"), (.off, "Off"), (.toggle, "Toggle"))
    }

    private static let pointingButtons = Set(UsageName.Page.button.names.values.compactMap { MouseButton($0.hid) }).union(MouseButton.quartzButtons)

    func buttons(_ title: LocalizedStringResource, selection: OptionSelection<MouseButton>, including selected: Set<MouseButton>, quartzOnly: Bool = false) -> some View {
        let choices = Self.pointingButtons.union(selected).filter { !quartzOnly || $0.cgMouseButton != nil }.sorted()
        return SearchPicker(title, choices.map { Identified($0, id: \.self) }, selection: selection) { PickerOption(Trigger.button($0.value).title) }
    }

    func axes(_ title: LocalizedStringResource, _ axes: Binding<PointerAxes>) -> some View {
        DisclosureGroup(title) {
            Toggle("Swap axes", isOn: axes.isSwapped)
            delta(axes.scale, "Horizontal scale", "Vertical scale")
            NumberField("Rotation", value: axes.rotation, unit: Text("rad"))
            Toggle("Discard horizontal", isOn: axes.discarded[dynamicMember: \.[contains: .horizontal]])
            Toggle("Discard vertical", isOn: axes.discarded[dynamicMember: \.[contains: .vertical]])
        }
    }

    func duration(_ title: LocalizedStringResource, _ value: Binding<Duration>) -> some View {
        NumberField(title, value: value.units(of: .milliseconds(1)), scale: .durations(in: .milliseconds(1)), unit: Text("ms"))
    }

    func index(_ title: LocalizedStringResource, _ selection: Binding<Int>) -> some View { NumberField(title, value: selection.real, scale: .init(in: 0 ... .infinity, step: 1)) }

    func coordinate(_ title: LocalizedStringResource, _ axis: Binding<MappingAction.Coordinate>) -> some View {
        let amount = axis.wrappedValue.amount
        return HStack {
            TextField(title, value: axis.amount, format: .number.grouping(.never))
            Self.choice(title, axis, (.points(amount), "Points"), (.percent(amount), "Percent")).labelsHidden()
        }
    }

    @ViewBuilder func userCommand(_ value: Binding<ActionValue.UserCommand>) -> some View {
        TextField("Socket path", text: value.endpoint[omitting: ""], prompt: Text("Default user socket"))
        EditableCell(
            Text("JSON payload"),
            value: Binding(
                get: { (try? String(decoding: value.wrappedValue.data, as: UTF8.self)) ?? "" },
                set: { text in do { value.payload.wrappedValue = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) } catch { session.report(error) } }))
    }

    func sources(_ sources: Binding<[InputSourcePattern]>) -> some View {
        Self.rows("Add input source", sources, adding: .init()) { source in
            VStack {
                pattern("Language", source.language)
                pattern("Source ID", source.id)
                pattern("Mode ID", source.modeID)
            }
        }
    }

    private func pattern(_ title: LocalizedStringResource, _ value: Binding<TextPattern?>) -> some View {
        patterns(title, Binding(get: { [value.wrappedValue].compactMap(\.self) }, set: { value.wrappedValue = $0.first }), limit: 1)
    }

    func patterns(_ title: LocalizedStringResource, _ values: Binding<[TextPattern]>, limit: Int? = nil) -> some View {
        TokenField(title, tokens: values, limit: limit, separators: .newlines, label: \.source, parse: { try? TextPattern($0) })
    }
}

nonisolated extension MappingAction.Coordinate {
    fileprivate var amount: Int {
        get {
            switch self {
            case .points(let value), .percent(let value): value
            }
        }
        set {
            self =
                switch self {
                case .points: .points(newValue)
                case .percent: .percent(newValue)
                }
        }
    }
}
