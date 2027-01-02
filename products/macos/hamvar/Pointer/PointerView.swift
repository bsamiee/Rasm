internal import Algorithms
internal import Color
internal import Containers
private import Files
internal import Foundation
internal import HIDDevices
internal import Host
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct PointerView: View {
    private struct Page: Hashable {
        let device: Device.ID?
        let subject: PointerSubject
        let scope: ScopedSettings<Profile, Device.ID, String>.Scope
    }

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme

    @State private var selected: Device.ID?
    @State private var pages: [Device.ID: PointerSubject] = [:]
    @State private var adding = false
    @State private var width: CGFloat = 0

    private let scope: ScopedSettings<Profile, Device.ID, String>.Scope?

    init(scope: ScopedSettings<Profile, Device.ID, String>.Scope? = nil, device: Device.ID? = nil) {
        self.scope = scope
        _selected = State(initialValue: device)
    }

    var body: some View {
        let readings = session.motion.readings
        let units = session.devices.all.filter { $0.isConnected && readings[$0.id] != nil }
        let profiles = session.store.profiles
        let active = session.motion.active
        let choices = PointerSubject.devices.compactMap { start -> Device? in
            let matching = units.filter { $0.kind == start.spec.kind }
            let assigned = scope.flatMap { scope in matching.first { profiles.profile(for: $0.id).map { .profile($0) } == scope } }
            let order = [selected, assigned?.id, active, session.devices.lastUsed(start.spec.kind)]
            return order.compacted().firstNonNil { matching[id: $0] } ?? matching.first
        }
        let current = [selected, active].compacted().firstNonNil { id in choices.first { $0.id == id } } ?? choices.first
        let editor = Group {
            switch current {
            case let device?:
                let shown = pages[device.id] ?? (device.kind == .trackpad ? .padTracking : PointerSubject.tracking)
                PanelSection {
                    header(shown, device: device, choices: choices).contextMenu {
                        ForEach(units) { unit in
                            Button {
                                selected = unit.id
                            } label: {
                                Label(unit.name, systemImage: unit.id == device.id ? "checkmark" : unit.kind.symbol)
                            }
                        }
                    }.modifier(Theme.panel.menu.row)
                    rows(shown, device: device, reading: readings[device.id], explicitOnly: false)
                }
            case nil: ContentUnavailableView("No pointing device", systemImage: "computermouse", description: Text("Connect a mouse or trackpad to adjust its response."))
            }
        }
        VStack(spacing: theme.spacing.section) {
            switch scope {
            case let scope?:
                let settings = profiles.settings(in: scope)
                ForEach(PointerSubject.allCases.filter { !$0.fields(in: settings).isEmpty }) { subject in
                    let device = choices.first { $0.kind == subject.spec.kind }
                    PanelSection(subject.spec.heading) { rows(subject, device: device, reading: device.flatMap { readings[$0.id] }, explicitOnly: true) }
                }
                DisclosureGroup("Add Values", isExpanded: $adding) { editor }
            case nil: editor
            }
        }.undoable(nil).onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }

    private func rows(_ subject: PointerSubject, device: Device?, reading: Motion.Reading?, explicitOnly: Bool) -> some View {
        let application = scope == nil ? session.motion.application : nil
        let destination = scope ?? device.flatMap { session.store.profiles.profile(for: $0.id) }.map { .profile($0) } ?? .shared
        return PointerRows(
            subject: subject, reading: reading, store: session.store, scope: destination, application: application, explicitOnly: explicitOnly, live: scope == nil,
            width: max(0, width - theme.spacing.contentPadding * 2)
        ) { unit in pages[unit] = .wheel }.id(Page(device: device?.id, subject: subject, scope: destination))
    }

    private func header(_ shown: PointerSubject, device: Device, choices: [Device]) -> some View {
        let group = shown.group
        let selection = Binding(get: { shown.first }, set: { start in selected = choices.first { $0.kind == start.spec.kind }?.id })
        let page = Binding(get: { (group.firstIndex(of: pages[device.id] ?? shown) ?? group.startIndex) + 1 }, set: { pages[device.id] = group[$0 - 1] })
        return HStack(spacing: theme.spacing.md) {
            TabRow("Device", PointerSubject.devices, selection: .init(selection)) { start in
                let unit = choices.first { $0.kind == start.spec.kind }
                let name = unit?.name ?? String(localized: start == .padTracking ? "No trackpad connected" : "No mouse connected")
                return PickerOption(name, icon: .system(start.spec.kind.symbol), isDisabled: unit == nil) { label in label.help(name) }
            }.buttonSizing(.fitted).labelStyle(.iconOnly)
            PageIndicator(
                page: page, count: group.count, boundary: .wrap, showsArrows: true, showsTitle: true, sizingTitles: PointerSubject.allCases.map { Text($0.spec.title) },
                title: { Text(group[$0 - 1].spec.title) }
            ) { _, selected, _ in Capsule().fill(.theme(selected ? .primary : .borderSubtle)).frame(height: theme.spacing.xxs) }
        }.buttonStyle(.plain)
    }
}
