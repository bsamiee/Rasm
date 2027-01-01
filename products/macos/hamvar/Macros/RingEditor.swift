internal import AppKit
internal import CasePaths
internal import CoreTransferable
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct RingEditor: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        @Bindable var store = session.store
        let ring = $store.preferences.macros.ring
        let app = session.actions.application
        let id = ring.wrappedValue.selected(session.actions.selectedSlot, in: app)
        HStack(alignment: .top, spacing: spacing.md) {
            ScrollView {
                VStack(spacing: spacing.section) {
                    RingView(detached: true)
                    if let id, let selection = Binding(ring[dynamicMember: \.[slot: id, in: app]]) {
                        PanelSection {
                            fields(selection)
                            ValueSlider("Center", value: ring.center, scale: .init(in: 8...60, step: 2), unit: Text("pt")).help("Movement inside this radius selects nothing.").panelRow()
                        }
                    }
                }
            }
            Divider()
            if let id {
                ActionCatalog(tools: .slot(allowsFolder: ring.wrappedValue.slots[id: id] != nil) { item in ring.wrappedValue.insert(item, at: id, in: app) }) { action in
                    ring.wrappedValue[slot: id, in: app] = .action(action)
                }
            }
        }
    }

    @ViewBuilder private func fields(_ content: Binding<Ring.Slot.Content>) -> some View {
        let item = content.wrappedValue
        HStack {
            Label(session.title(for: item), systemImage: item.symbol)
            Spacer()
            if !item.is(\.empty) { Button("Clear slot", systemImage: "minus.circle") { content.wrappedValue = .empty }.labelStyle(.iconOnly) }
        }.panelRow()
        switch item {
        case .empty: Text("Choose an action or drop it on the slot.").foregroundStyle(.secondary).panelRow(.detail)
        case .action: if let action = content[case: \.action] { ActionEditor(action: action).panelRow() }
        case .value:
            if let value = content[case: \.value] {
                Picker("Adjust", selection: value.target) { ForEach(ActionValue.Level.allCases, id: \.self) { target in Text(target.title).tag(target) } }.panelRow()
                let scale = ActionValue.Level.scale
                ValueSlider("Range", range: value.range, scale: scale, leastSpan: scale.increment, unit: Text("%")).panelRow()
                ValueSlider("Step", value: value.step, scale: scale.restricted(to: scale.increment...scale.range.upperBound), unit: Text("%")).panelRow()
                Picker("Commits", selection: value.acceptsOnClick) {
                    Text("On release").tag(false)
                    Text("On a second click").tag(true)
                }.panelRow()
            }
        case .folder:
            if let folder = content[case: \.folder] {
                TextField("Folder name", text: folder.0).panelRow()
                Button("Add slot", systemImage: "plus") {
                    let child = Ring.Slot(content: .empty)
                    folder.1.wrappedValue.append(child)
                    session.actions.selectedSlot = child.id
                }.panelRow()
            }
        }
    }
}

struct RingView: View {
    var detached = false
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    private var ring: Ring { session.store.preferences.macros.ring }
    private var app: String? { session.actions.application }
    private var selected: UUID? { ring.selected(session.actions.selectedSlot, in: app) }

    var body: some View {
        @Bindable var actions = session.actions
        let slots = ring.resolved(for: app)
        let selection = selected
        let parent = slots.first { slot in slot.id == selection || slot.content.children?.contains { $0.id == selection } == true }
        PanelSection {
            HStack {
                Button("Everywhere") { actions.application = nil }.disabled(app == nil)
                ApplicationPicker(selection: $actions.application)
                Spacer()
                Button("Preview", systemImage: "eye") { session.actions.preview() }.labelStyle(.iconOnly)
                if !detached { Button("Edit ring", systemImage: "arrow.up.left.and.arrow.down.right") { session.navigation.present(.ring) }.labelStyle(.iconOnly) }
            }.panelRow()
            diagram(slots, active: parent?.id)
            if detached { if let parent, let children = parent.content.children { folder(parent, children: children) } } else { ForEach(slots) { slot in row(slot, active: slot.id == parent?.id) } }
        }
    }

    private func diagram(_ slots: [Ring.Slot], active selection: UUID?) -> some View {
        let diameter = detached ? 230.0 : 190.0
        let radius = diameter / 2 - spacing.lg * 2
        let metrics = RadialMetrics(outerRadius: diameter / 2, cardinalBiasDegrees: 0)
        let gestures = session.actionUses.filter { $0.isBinding && $0.action == .ring }
        return ZStack {
            Circle().strokeBorder(.secondary.opacity(0.22)).padding(spacing.lg * 2)
            Button {
                switch gestures.first {
                case let link?: session.open(link.id)
                case nil: session.navigation.show(.bindings)
                }
            } label: {
                Image(systemName: "computermouse").foregroundStyle(.secondary).frame(width: spacing.lg * 3, height: spacing.lg * 3).background(.quaternary, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel("Ring bindings").help(gestures.isEmpty ? "Open Bindings" : gestures.map(\.title).joined(separator: ", ")).contextMenu {
                ForEach(gestures) { link in Button(link.title) { session.open(link.id) } }
            }
            RadialLayout(radius: radius, metrics: metrics) {
                ForEach(slots) { slot in
                    let active = slot.id == selection
                    Button {
                        choose(slot)
                    } label: {
                        Image(systemName: slot.content.symbol).font(.body).frame(width: spacing.lg * 3, height: spacing.lg * 3).background(.background, in: Circle()).overlay {
                            Circle().strokeBorder(.primary.opacity(active ? 0.8 : 0.15), lineWidth: active ? 2 : 1)
                        }.opacity(inherited(slot) ? 0.45 : 1).overlay(alignment: .topTrailing) { marker(slot) }
                    }.buttonStyle(.plain).help(source(slot)).accessibilityLabel(session.title(for: slot.content)).dropDestination(for: ActionValue.self, isEnabled: true) { items, _ in
                        drop(items, on: slot)
                    }.dropDestination(for: ActionCatalog.Item.self, isEnabled: true) { items, _ in drop(items, on: slot) }.reorderItem(slot.id)
                }.reorderable()
            }
        }.reorders(slots) { ids, destination in
            let base = Array(ring.slots)
            session.store.preferences.macros.ring.slots = IdentifiedArray(uniqueElements: base.moving(ids, to: destination) ?? base)
        }.frame(width: diameter, height: diameter).frame(maxWidth: .infinity).padding(.vertical, spacing.md)
    }

    private func row(_ slot: Ring.Slot, active: Bool) -> some View {
        HStack {
            Button {
                choose(slot)
            } label: {
                HStack {
                    Label(session.title(for: slot.content), systemImage: slot.content.symbol).lineLimit(1)
                    marker(slot)
                    Spacer()
                    switch slot.content {
                    case .folder(_, let children): Text(children.count, format: .number).foregroundStyle(.secondary)
                    default: EmptyView()
                    }
                }.contentShape(.rect)
            }.buttonStyle(.plain).opacity(inherited(slot) ? 0.45 : 1).help(source(slot))
            if case .value(let value) = slot.content { LevelBar(value: value).id(value.target).opacity(inherited(slot) ? 0.45 : 1) }
            Button("Edit", systemImage: "chevron.right") {
                session.actions.selectedSlot = slot.id
                session.navigation.present(.ring)
            }.labelStyle(.iconOnly)
        }.panelRow(.detail).background(.primary.opacity(active ? 0.06 : 0)).dropDestination(for: ActionValue.self, isEnabled: true) { items, _ in drop(items, on: slot) }.dropDestination(
            for: ActionCatalog.Item.self, isEnabled: true
        ) { items, _ in drop(items, on: slot) }
    }

    private func folder(_ parent: Ring.Slot, children: [Ring.Slot]) -> some View {
        VStack {
            Button(parent.content.title, systemImage: "folder") { session.actions.selectedSlot = parent.id }
            ForEach(children) { child in
                HStack {
                    Button(session.title(for: child.content), systemImage: child.content.symbol) { session.actions.selectedSlot = child.id }
                    Spacer()
                    ReorderButtons(child.id)
                    Button("Remove", systemImage: "minus.circle") {
                        replace(parent, with: children.filter { $0.id != child.id })
                        session.actions.selectedSlot = parent.id
                    }.labelStyle(.iconOnly)
                }.background(.primary.opacity(session.actions.selectedSlot == child.id ? 0.06 : 0)).reorderItem(child.id).dropDestination(for: ActionValue.self, isEnabled: true) { items, _ in
                    drop(items, on: child)
                }.dropDestination(for: ActionCatalog.Item.self, isEnabled: true) { items, _ in drop(items, on: child) }
            }.reorderable()
        }.reorders(children) { ids, destination in replace(parent, with: children.moving(ids, to: destination) ?? children) }.panelRow()
    }

    private func replace(_ parent: Ring.Slot, with children: [Ring.Slot]) { session.store.preferences.macros.ring.assign(.folder(parent.content.title, children), to: parent.id, in: app) }

    private func drop(_ items: [ActionValue], on slot: Ring.Slot) {
        switch items.first {
        case let action? where action != .ring:
            session.actions.selectedSlot = slot.id
            session.store.preferences.macros.ring[slot: slot.id, in: app] = .action(action)
        default: break
        }
    }

    private func drop(_ items: [ActionCatalog.Item], on slot: Ring.Slot) {
        session.actions.selectedSlot = slot.id
        session.store.preferences.macros.ring.insert(items.first, at: slot.id, in: app)
    }

    private func choose(_ slot: Ring.Slot) {
        session.actions.selectedSlot = slot.id
        switch app {
        case let name? where NSEvent.modifierFlags.contains(.option): session.store.preferences.macros.ring.assign(nil, to: slot.id, in: name)
        default: ()
        }
    }

    private func inherited(_ slot: Ring.Slot) -> Bool { app.map { ring.overrides[$0]?[slot.id] == nil } ?? false }

    @ViewBuilder private func marker(_ slot: Ring.Slot) -> some View { if app != nil, !inherited(slot) { Circle().fill(.primary).frame(width: spacing.item, height: spacing.item) } }

    private func source(_ slot: Ring.Slot) -> String {
        let base = ring.slots[id: slot.id].map { session.title(for: $0.content) } ?? ""
        return switch app {
        case let name? where !inherited(slot): "\(session.title(for: slot.content)) · \(name). Option-click to restore \(base)."
        default: "\(session.title(for: slot.content)) · Everywhere"
        }
    }

    private struct LevelBar: View {
        let value: Ring.Value
        @Environment(Session.self) private var session
        @State private var reading: Double?

        var body: some View {
            Group {
                if let reading {
                    ValueSlider(
                        "\(value.target.title)",
                        value: Binding(
                            get: { reading },
                            set: { change in
                                self.reading = change
                                session.run(.level(value.target, change))
                            }), scale: value.scale, unit: Text("%")
                    ).labelsHidden().editCommit(.atEnd)
                }
            }.task(id: session.actions.isShowingRing) { do { reading = try await session.actions.level(value.target) } catch ActionError.cancelled { return } catch { session.report(error) } }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Ring {
    fileprivate func selected(_ id: UUID?, in application: String?) -> UUID? { id.flatMap { self[slot: $0, in: application] != nil ? $0 : nil } ?? slots.first?.id }

    subscript(slot id: UUID, in application: String?) -> Slot.Content? {
        get {
            let root = application.flatMap { overrides[$0]?[id] } ?? slots[id: id]?.content
            return root ?? resolved(for: application).lazy.compactMap(\.content.children).joined().first { $0.id == id }?.content
        }
        set {
            switch slots[id: id] {
            case .some: assign(newValue, to: id, in: application)
            case nil:
                let parent = resolved(for: application).first { $0.content.children?.contains { $0.id == id } == true }
                switch (parent, newValue) {
                case (let root?, let value?):
                    let children = root.content.children?.map { $0.id == id ? Slot(id: id, content: value) : $0 } ?? []
                    assign(.folder(root.content.title, children), to: root.id, in: application)
                default: ()
                }
            }
        }
    }

    fileprivate mutating func insert(_ item: ActionCatalog.Item?, at id: UUID, in app: String?) {
        switch item {
        case .value: self[slot: id, in: app] = .value(.init(target: .volume))
        case .folder where slots[id: id] != nil: assign(.folder(ActionCatalog.Item.folder.rawValue, [.init(content: .empty)]), to: id, in: app)
        default: ()
        }
    }
}
