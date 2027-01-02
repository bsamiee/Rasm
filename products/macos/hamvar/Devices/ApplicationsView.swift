internal import Algorithms
internal import Containers
private import Files
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ApplicationsView: View {
    @Environment(Session.self) private var session

    var body: some View {
        let titles = session.overrideTitles
        PanelSection {
            ForEach(titles.keys.sorted(), id: \.self) { id in OverrideRow(destination: .application(id), titles: titles[id, default: []]) { ApplicationLabel(bundleID: id) } }
            ApplicationPicker(selection: .init(onSelect: { session.navigation.show(.application($0)) })).buttonStyle(.menuRow(dismissesPanel: false))
        }
    }
}

struct ApplicationOverrides: View {
    let bundleID: String

    @Environment(Session.self) private var session
    @Environment(\.theme.menu.row) private var row

    var body: some View {
        let store = session.store
        PointerView(scope: .application(bundleID))
        store.profiles.applications[bundleID].map { _ in
            PanelSection {
                Button("Use inherited pointer values", systemImage: Theme.panel.symbols.undo.name) { store.profiles.remove(application: bundleID) }.buttonStyle(.menuRow(dismissesPanel: false))
            }
        }
        PanelSection("Bindings") {
            ForEach(store.snapshot.rules.flatMap { rule in rule.bindings.filter { rule.applications(of: $0).contains(bundleID) } }) { binding in
                let output = binding.outputs.first { $0.condition.applications.contains(bundleID) } ?? binding.outputs.first
                Button(binding.title, systemImage: binding.trigger.symbol) { session.open(.row(binding.id, output?.phase ?? .pressed, output: output?.id)) }.buttonStyle(
                    .menuRow(dismissesPanel: false))
            }
            TriggerMenu(select: insert) { Label("Add binding", systemImage: Theme.panel.symbols.add.name) }.modifier(row)
        }
        slots(of: store.macros.radialMenu)
    }

    private func insert(_ trigger: Trigger) {
        let binding = TriggerBinding<ActionValue>(trigger: trigger)
        session.store.snapshot.insert(binding, under: .application(bundleID), named: ApplicationLabel.title(session.actions.applicationNames[bundleID]))
        session.open(.row(binding.id, .pressed))
    }

    private func slots(of radialMenu: RadialMenuSlots<SlotContent, String>) -> some View {
        PanelSection("Radial Menu") {
            ForEach(radialMenu.resolved(for: bundleID).filter { !radialMenu.isInherited($0.id, in: bundleID) }) { slot in
                Button(session.title(for: slot.content), systemImage: slot.content.label.symbol) { session.open(.slot(bundleID, slot.id)) }.contextMenu {
                    Button("Use the slot from Everywhere") { session.store.macros.radialMenu[slot: slot.id, in: bundleID] = nil }
                }
            }
            Button("Edit radial menu", systemImage: "circle.grid.cross") {
                (session.actions.application, session.actions.selectedSlot) = (bundleID, nil)
                session.navigation.present(.radialMenu)
            }
        }.buttonStyle(.menuRow(dismissesPanel: false))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    fileprivate var overrideTitles: [String: [String]] {
        let menu = store.macros.radialMenu
        let pointer = store.profiles.applications.mapValues(\.titles)
        let bindings = Dictionary(store.snapshot.rules.lazy.flatMap { rule in rule.bindings.flatMap { binding in rule.applications(of: binding).map { ($0, [binding.title]) } } }, uniquingKeysWith: +)
        let slots = menu.overrides.mapValues { overrides in menu.slots.compactMap { overrides[$0.id].map { title(for: $0) } } }
        return pointer.merging(bindings, uniquingKeysWith: +).merging(slots, uniquingKeysWith: +).filter { !$0.value.isEmpty }
    }
}

extension MappingRule {
    fileprivate func applications(of binding: TriggerBinding<Action>) -> Set<String> {
        condition.applications.union(binding.condition.applications).union(binding.outputs.flatMap(\.condition.applications))
    }
}
