internal import CasePaths
internal import Encoding
internal import Files
internal import Foundation
private import HamvarIntents
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct RadialMenuSettingsView: View {
    var presentation: RadialMenuStyle.Presentation = .editor

    @Environment(Session.self) private var session
    @Environment(\.locale) private var locale
    @Environment(\.theme.radialMenu) private var style

    var body: some View {
        @Bindable var store = session.store
        @Bindable var actions = session.actions
        let settings = $store.macros.radialMenu
        let application = actions.application
        RadialMenuEditor(settings, in: application, selection: $actions.selectedSlot, presentation: presentation, row: .detail, resetTitle: Text("Use the slot from Everywhere")) { content in
            (session.title(for: content), content.label.symbol)
        } header: {
            HStack {
                ApplicationPicker(selection: .init($actions.application), unset: "Everywhere").help("Where the slots apply. A slot set for one application replaces that slot while it is in front.")
                presentation == .preview
                    ? Group {
                        Spacer()
                        Group {
                            Button("Show at the pointer", systemImage: Theme.panel.symbols.reveal.name) { actions.preview() }
                            Button("Edit in a window", systemImage: "arrow.down.right.and.arrow.up.left") { session.navigation.present(.radialMenu) }
                        }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    } : nil
            }
        } center: {
            bindings
        } slot: { slot, button in
            let hint = help(for: slot, in: application)
            button.help(hint).accessibilityHint(hint).catalogDrop { session.assign($0, to: slot.id) }
        } accessory: { slot in
            switch slot.content {
            case .value(let value): LevelSlider(value: value).id(value.target)
            case .submenu(_, let children): Text(children.count, format: .number).monospacedDigit().foregroundStyle(.theme(.secondary))
            case .action, .empty:
                Button("Edit slot", systemImage: "slider.horizontal.3") {
                    actions.selectedSlot = slot.id
                    session.navigation.present(.radialMenu)
                }.labelStyle(.iconOnly).buttonStyle(.borderless).shownOnHover()
            }
        } fields: { content in
            fields(content)
            ValueSlider("Center", selection: .value(settings.center), scale: style.centerScale, unit: Text("pt")).help("Movement inside this radius selects nothing").modifier(Theme.panel.menu.row)
        } catalog: { id in
            ActionCatalog(tools: .slot { session.assign(.items([$0]), to: id) }) { session.assign(.actions([$0]), to: id) }
        }
    }

    private func help(for slot: RadialMenuSlot<SlotContent>, in application: String?) -> Text {
        let menu = session.store.macros.radialMenu
        let base = menu.slots[id: slot.id].map { session.title(for: $0.content) }
        return switch (application, base) {
        case (nil, _), (_, nil): Text(verbatim: session.title(for: slot.content))
        case (.some, .some) where menu.isInherited(slot.id, in: application): Text("From Everywhere")
        case (let id?, let title?): Text("Set for \(ApplicationLabel.title(session.actions.applicationNames[id], locale: locale)). Option-click to restore \(title) from Everywhere.")
        }
    }

    private var bindings: some View {
        let gestures = session.actionUses.filter { $0.isBinding && $0.action == .radialMenu }
        return Button("Radial menu bindings", systemImage: Snapshot.appSymbol) {
            switch gestures.first {
            case let link?: session.open(link.id)
            case nil: session.navigation.show(.bindings)
            }
        }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.theme(.secondary)).help(
            gestures.isEmpty ? Text("Open Bindings") : Text(verbatim: gestures.map { String(localized: $0.title) }.formatted(.list(type: .and)))
        ).contextMenu { ForEach(gestures) { link in Button(link.title) { session.open(link.id) } } }
    }

    @ViewBuilder private func fields(_ content: Binding<SlotContent>) -> some View {
        HStack {
            Label(session.title(for: content.wrappedValue), systemImage: content.wrappedValue.label.symbol)
            Spacer()
            content.wrappedValue.is(\.empty) ? nil : Button("Clear slot", systemImage: style.removeSymbol.name) { content.wrappedValue = .empty }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }.modifier(Theme.panel.menu.row)
        content[case: \.empty].map { _ in Text("Choose an action or drop it on the slot").foregroundStyle(.theme(.secondary)).modifier(RowMetrics.detail) }
        content[case: \.action].map { action in ActionEditor(action: action).modifier(Theme.panel.menu.row) }
        content[case: \.value].map(controls)
        content[case: \.submenu].map { submenu in EditableCell(Text("Submenu name"), value: submenu.0, rule: .nonEmpty()).modifier(Theme.panel.menu.row) }
    }

    @ViewBuilder private func controls(_ value: Binding<SlotContent.Value>) -> some View {
        let scale = ActionValue.Level.scale
        Picker("Adjust", selection: value.target) { ForEach(ActionValue.Level.allCases, id: \.self) { target in Text(target.kind.title).tag(target) } }.modifier(Theme.panel.menu.row)
        ValueSlider("Range", selection: .range(value.range, leastSpan: scale.increment), scale: scale, unit: Text("%")).modifier(Theme.panel.menu.row)
        ValueSlider("Step", selection: .value(value.step), scale: scale.restricted(to: scale.increment...scale.range.upperBound), unit: Text("%")).modifier(Theme.panel.menu.row)
        Picker("Commits", selection: value.acceptsOnClick) {
            Text("On release").tag(false)
            Text("On a second click").tag(true)
        }.help("A press and release without moving commits on a click instead").modifier(Theme.panel.menu.row)
    }
}

private struct LevelSlider: View {
    let value: SlotContent.Value
    @Environment(Session.self) private var session
    @State private var reading: Double?

    var body: some View {
        Group {
            reading.map { reading in
                ValueSlider(value.target.kind.title, selection: .value(Binding(get: { reading }, set: write)), scale: value.scale, unit: Text("%")).labelsHidden().editCommit(.atEnd).help(
                    "Scroll or drag on the slot while the radial menu is open to change it")
            }
        }.task(id: session.actions.menu.session.isPresented) {
            do throws(ActionError) { reading = try await session.actions.level(value.target) } catch .cancelled { return } catch { session.report(error) }
        }
    }

    private func write(_ percent: Double) {
        reading = percent
        session.actions.run(.level(value.target, percent))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SlotContent {
    fileprivate static func selection(from entry: CatalogEntry) -> Self? {
        switch entry {
        case .actions(let actions): actions.first { $0 != .radialMenu }.map(Self.action)
        case .items(let items): items.lazy.compactMap(Self.init).first
        }
    }

    private init?(_ item: ActionCatalog.Item) {
        switch item {
        case .value: self = .value(.init(target: .volume))
        case .submenu: self = .submenu(String(localized: item.label.title), [.init(content: .empty)])
        case .wait, .onlyIf, .times: return nil
        }
    }
}

extension Session {
    fileprivate func assign(_ entry: CatalogEntry, to slot: UUID) {
        let prior = (menu: store.macros.radialMenu, slot: actions.selectedSlot)
        let assigned = SlotContent.selection(from: entry).map { content in
            var menu = prior.menu
            menu[slot: slot, in: actions.application] = content
            return (menu: menu, slot: UUID?.some(slot))
        }
        (store.macros.radialMenu, actions.selectedSlot) = assigned ?? prior
    }
}
