internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import SwiftUI
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

struct Presets: View {
    @Environment(Session.self) private var session
    @State private var application: String?
    @State private var shortcut = ""
    @State private var left: String?
    @State private var right: String?

    var body: some View {
        PanelSection("Rules") {
            let dock: [(ContactGesture, WindowCommand)] = [(.swipeUp, .system(command: .unminimize)), (.swipeDown, .system(command: .minimize))]
            rule(
                "Windows", symbol: "macwindow", condition: .any([.region(.titleBar), .region(.menuBar), .region(.dock)]),
                commands: [
                    (.swipeLeft, .place(.half(.left))), (.swipeRight, .place(.half(.right))), (.swipeUp, PlacementPreset.maximize.command), (.swipeDown, .system(command: .minimize)),
                    (.pinchIn, .system(command: .close)), (.pinchOut, .system(command: .fullscreen)), (.clockwise, .display(.next)), (.counterclockwise, .display(.previous))
                ]
            ) { gesture in dock.contains { $0.0 == gesture } ? .not(.region(.dock)) : .all([]) }
            rule("Dock", symbol: "menubar.dock.rectangle", condition: .region(.dock), commands: dock)
        }
        PanelSection("Macros") {
            DisclosureGroup("Copy through a Shortcut") {
                ShortcutField(name: $shortcut)
                Button("Add") { session.add(Macro(name: "Copy through a Shortcut", steps: [JSONDocument(.init(operation: .action(.transformSelection(shortcut), target: .focused)))])) }.disabled(
                    shortcut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.panelRow()
            DisclosureGroup("Open a workspace") {
                LabeledContent("Left") { ApplicationPicker(selection: $left) }
                LabeledContent("Right") { ApplicationPicker(selection: $right) }
                let choices = [(left, Direction.left), (right, Direction.right)]
                Button("Add") {
                    let steps = choices.compactMap { bundle, edge in bundle.map { JSONDocument(Macro.Step(operation: .action(.application($0, placement: .half(edge))))) } }
                    session.add(Macro(name: "Open a workspace", steps: steps))
                }.disabled(left == nil || right == nil || left == right)
                if left != nil, left == right { Text("Choose two different applications.").foregroundStyle(.secondary) }
            }.panelRow()
        }
        PanelSection("Slot sets") {
            ApplicationPicker(selection: $application).panelRow()
            slots(
                "Browser slots",
                [.action(.key(.init(Key("["), [.command]))), .action(.key(.init(Key("]"), [.command]))), .action(.key(.init(Key("t"), [.command]))), .action(.key(.init(Key("t"), [.command, .shift])))]
            )
            slots("Media slots", [.value(.init(target: .volume)), .value(.init(target: .brightness)), .action(.system(.mute)), .action(.system(.screenshot))])
        }
    }

    private func rule(_ name: String, symbol: String, condition: InputCondition, commands: [(ContactGesture, WindowCommand)], when: (ContactGesture) -> InputCondition = { _ in .all([]) }) -> some View
    {
        let rows = commands.map { gesture, action in (trigger: InputTrigger.gesture(gesture, fingers: 2), condition: when(gesture), action: ActionValue.window(action)) }
        let installed = session.store.preferences.bindings.rules.first { rule in
            rule.condition == condition
                && rows.allSatisfy { expected in
                    rule.rows.contains { row in
                        row.target == .underPointer && row.condition == expected.condition && row.trigger == expected.trigger && row.disposition == .run
                            && row.outputs.map(\.action) == [expected.action]
                    }
                }
        }
        return HStack {
            Label("\(name) by gesture", systemImage: symbol)
            Spacer()
            if let installed {
                Button("View in Bindings", systemImage: "checkmark") {
                    session.input.selectedRow = installed.rows.first?.id
                    session.navigation.show(.bindings)
                }.labelStyle(.iconOnly)
            } else {
                Button("Add") {
                    let bindings = rows.map { row in InputBinding(trigger: row.trigger, condition: row.condition, target: .underPointer, outputs: [.init(action: row.action)]) }
                    session.store.preferences.bindings.rules.append(.init(name: name, condition: condition, rows: bindings))
                }
            }
        }.panelRow()
    }

    private func slots(_ name: String, _ contents: [Ring.Slot.Content]) -> some View {
        let ring = session.store.preferences.macros.ring
        let assignments = Array(zip(ring.slots.ids, contents))
        let installed = application.flatMap { ring.overrides[$0] }.map { values in assignments.allSatisfy { id, content in values[id] == content } } ?? false
        return HStack {
            Label(name, systemImage: "circle.grid.cross")
            Spacer()
            if let application {
                Button(installed ? "Edit" : "Add") {
                    switch ring.overrides[application] {
                    case .some where installed: break
                    default: session.store.preferences.macros.ring.overrides[application, default: [:]].merge(assignments) { _, replacement in replacement }
                    }
                    session.actions.application = application
                    session.actions.selectedSlot = assignments.first?.0
                    session.navigation.present(.ring)
                }.disabled(assignments.count != contents.count)
            }
        }.panelRow()
    }
}
