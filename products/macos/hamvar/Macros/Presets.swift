internal import Carbon.HIToolbox
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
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

    var body: some View {
        PanelSection { ForEach(RulePreset.gestures(), id: \.rule.condition) { preset in rule(preset) } }
        PanelSection {
            macro("Copy through a Shortcut", help: "Copies the selection, runs a Shortcut on it and pastes the result", actions: [.transformSelection(nil)], target: .focused)
            macro("Open a workspace", help: "Opens two applications and places each on its half of the display", actions: [Direction.left, .right].map { .application(nil, placement: .half($0)) })
        }
        PanelSection { ForEach(SlotPreset.all) { preset in slots(preset) } }
    }

    private func macro(_ title: LocalizedStringResource, help: LocalizedStringResource, actions: [ActionValue], target: ActionTarget? = nil) -> some View {
        row(title: title, symbol: "wand.and.stars", help: help) {
            session.addMacro(named: String(localized: title), steps: actions.map { JSONDocument(.init(operation: .action(.init(action: $0), target: target))) })
        }
    }

    private func row(title: LocalizedStringResource, symbol: String, help: LocalizedStringResource, add: @escaping () -> Void) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            Button("Add", action: add)
        }.help(Text(help)).modifier(Theme.panel.menu.row)
    }

    @ViewBuilder private func rule(_ preset: RulePreset) -> some View {
        switch preset.installed(in: session.store.snapshot.rules) {
        case let installed?:
            Button {
                session.input.selectedRow = installed.bindings.first?.id
                session.navigation.show(.bindings)
            } label: {
                HStack {
                    Label(preset.title, systemImage: preset.symbol)
                    Spacer()
                    Image(systemName: Theme.panel.symbols.selected.name).accessibilityLabel("Added")
                }
            }.buttonStyle(.menuRow(dismissesPanel: false)).help("Open its rule in Bindings")
        case nil: row(title: preset.title, symbol: preset.symbol, help: preset.help) { session.store.snapshot.rules.append(preset.rule) }
        }
    }

    private func slots(_ preset: SlotPreset) -> some View {
        func assign(_ application: String?) {
            session.store.macros.radialMenu.assign(preset.contents, in: application)
            (session.actions.application, session.actions.selectedSlot) = (application, session.store.macros.radialMenu.slots.ids.first)
            session.navigation.present(.radialMenu)
        }
        return ApplicationPicker(selection: .init(onSelect: assign, onClear: { assign(nil) }), unset: "Everywhere") {
            HStack {
                Label(preset.title, systemImage: ActionValue.radialMenu.descriptor.symbol)
                Spacer()
                Text("Add").foregroundStyle(.theme(.accent))
            }
        }.buttonStyle(.menuRow(dismissesPanel: false)).help(Text(preset.help))
    }
}

private struct RulePreset {
    static func gestures(fingers: Int = 2) -> [Self] {
        let dock: [(ContactGesture, WindowCommand)] = [(.swipeUp, .system(.unminimize)), (.swipeDown, .system(.minimize))]
        let windows: [(ContactGesture, WindowCommand)] = [
            (.swipeLeft, .place(.half(.left))), (.swipeRight, .place(.half(.right))), (.swipeUp, .place(.maximize)), (.swipeDown, .system(.minimize)), (.pinchIn, .system(.close)),
            (.pinchOut, .system(.fullscreen)), (.clockwise, .display(.next)), (.counterclockwise, .display(.previous))
        ]
        let claimed = Set(dock.map(\.0))
        return [
            Self(
                title: "Windows by gesture", symbol: "macwindow", help: "Use \(fingers) fingers on a title bar, a Dock icon or the menu bar to place, minimize, close and move windows.",
                rule: rule(String(localized: "Windows"), fingers: fingers, over: .any([.region(.titleBar), .region(.menuBar), .region(.dock)]), windows) { gesture in
                    claimed.contains(gesture) ? .not(.region(.dock)) : .always
                }),
            Self(
                title: "Dock by gesture", symbol: "menubar.dock.rectangle", help: "On a Dock icon, a swipe up restores that application's windows and a swipe down minimizes them",
                rule: rule(String(localized: "Dock"), fingers: fingers, over: .region(.dock), dock) { _ in .always })
        ]
    }

    let title: LocalizedStringResource
    let symbol: String
    let help: LocalizedStringResource
    let rule: MappingRule<ActionValue>

    private static func rule(
        _ name: String, fingers: Int, over region: RuleCondition, _ commands: [(ContactGesture, WindowCommand)], when: (ContactGesture) -> RuleCondition
    ) -> MappingRule<ActionValue> {
        let rows = commands.map { gesture, command in
            TriggerBinding<ActionValue>(trigger: .gesture(gesture, fingers: fingers), condition: when(gesture), target: .underPointer, outputs: [.init(action: .window(command))])
        }
        return MappingRule(name: name, condition: region, bindings: rows)
    }

    func installed(in rules: some Sequence<MappingRule<ActionValue>>) -> MappingRule<ActionValue>? {
        rules.first { candidate in candidate.condition == rule.condition && rule.bindings.allSatisfy { row in candidate.bindings.contains(where: row.isSameRow(as:)) } }
    }
}

private struct SlotPreset: Identifiable {
    let id = UUID()
    static let all: [Self] = [
        Self(
            title: "Browser slots", help: "Back, forward, new tab and reopen tab, where you choose",
            contents: [
                SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_LeftBracket), modifiers: [.command]), SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_RightBracket), modifiers: [.command]),
                SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_T), modifiers: [.command]), SystemShortcut(keyCode: CGKeyCode(kVK_ANSI_T), modifiers: [.command, .shift])
            ].map { .action(.key($0.chord)) }),
        Self(
            title: "Media slots", help: "Volume, brightness, mute and screenshot, where you choose",
            contents: [.value(.init(target: .volume)), .value(.init(target: .brightness)), .action(.system(.mute)), .action(.system(.screenshot))])
    ]

    let title: LocalizedStringResource
    let help: LocalizedStringResource
    let contents: [SlotContent]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TriggerBinding {
    fileprivate func isSameRow(as other: Self) -> Bool {
        var row = self
        row.id = other.id
        row.outputs = zip(outputs, other.outputs).map { output, template in
            var aligned = output
            aligned.id = template.id
            return aligned
        }
        return outputs.count == other.outputs.count && row == other
    }
}
