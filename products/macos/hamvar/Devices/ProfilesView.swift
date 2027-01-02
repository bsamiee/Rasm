internal import Containers
internal import Files
internal import Foundation
private import Host
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct ProfilesView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.menu.row) private var row
    @State private var draft: String?

    var body: some View {
        let named = session.store.profiles.named
        let devices = session.devices.all.filter(\.isPointing)
        devices.isEmpty ? nil : PanelSection(rows: .device) { ForEach(devices) { device in ProfileAssignment(device: device) } }
        PanelSection {
            ForEach(named) { profile in OverrideRow(destination: .profile(profile.id), titles: profile.settings.titles) { Label(profile.name, systemImage: "slider.horizontal.2.square").lineLimit(1) }
            }
            draft.map { draft in EditableCell(Text("New Profile"), value: Binding(get: { draft }, set: create), rule: .nonEmpty(), isEditing: $draft.isPresent(or: "")).modifier(row) }
            draft == nil
                ? Button {
                    draft = ""
                } label: {
                    Label("New Profile", systemImage: Theme.panel.symbols.add.name).foregroundStyle(.theme(.secondary))
                }.buttonStyle(.menuRow(dismissesPanel: false)).help(
                    named.isEmpty ? Text("One set of values applies to every device until you make a profile") : Text("Makes an empty profile, named in place")) : nil
        }
    }

    private func create(_ name: String) { session.navigation.show(.profile(session.store.profiles.create(name))) }
}

private struct ProfileAssignment: View {
    let device: Device

    @Environment(Session.self) private var session

    var body: some View {
        let profiles = session.store.profiles
        let assignment = Binding(get: { profiles.profile(for: device.id) }, set: { session.store.profiles.assign($0, to: device.id) })
        let name = assignment.wrappedValue.flatMap { profiles[$0]?.name }
        LabeledContent {
            SearchPicker("Profile for \(device.name)", Array(profiles.named), selection: .init(assignment), prompt: "None") { PickerOption($0.name) }.disabled(profiles.named.isEmpty)
                .accessibilityValue(name.map { Text(verbatim: $0) } ?? Text("Shared values")).help(name.map { Text(verbatim: $0) } ?? Text("No profile: the values every device shares"))
        } label: {
            Label {
                Text(verbatim: device.name).lineLimit(1).foregroundStyle(.theme(device.connection == .away ? .muted : .primary))
            } icon: {
                device.statusGlyph
            }.help(device.detail)
        }
    }
}

struct ProfileView: View {
    let id: Profile.ID

    @Environment(Session.self) private var session

    var body: some View {
        let profiles = session.store.profiles
        let assigned = session.devices.all.first { $0.isPointing && $0.isConnected && profiles.profile(for: $0.id) == id }
        PointerView(scope: .profile(id), device: assigned?.id).onChange(of: profiles[id] == nil, initial: true) { _, isDeleted in
            session.navigation.retain { page in !isDeleted || page != .profile(id) }
        }
    }
}

struct ProfileTitle: View {
    let id: Profile.ID

    @Environment(Session.self) private var session
    @State private var isRenaming = false

    var body: some View {
        let store = session.store
        store.profiles[id].map { profile in
            Group {
                isRenaming ? EditableCell(Text("Name"), value: Binding(get: { profile.name }, set: { store.profiles.rename(id, to: $0) }), rule: .nonEmpty(), isEditing: $isRenaming).id(id) : nil
                isRenaming
                    ? nil
                    : HStack {
                        Text(verbatim: profile.name).helpWhenTruncated(Text(verbatim: profile.name))
                        Menu("Profile", systemImage: Theme.panel.symbols.more.name) {
                            Button("Rename") { isRenaming = true }
                            RestoreMenu { try await store.restore(id, from: $0) }
                            Button("Delete", systemImage: Theme.panel.symbols.delete.name, role: .destructive) { store.profiles.remove(id) }.help("Assigned devices return to shared values")
                        }.menuStyle(.accessory())
                    }
            }
        }
    }
}

struct RestoreMenu: View {
    var run: ActionRun?
    let restore: @MainActor (FileVersion) async throws(any Error) -> Void
    @Environment(Session.self) private var session

    var body: some View {
        let store = session.store
        Menu("Restore") {
            ForEach(store.versions) { version in
                AsyncActionButton(run: run, onFailure: { session.report($0) }, action: { try await restore(version) }) {
                    Text(version.modificationDate, format: .dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3)))
                }
            }
        }.disabled(store.versions.isEmpty)
    }
}

struct OverrideRow<Title: View>: View {
    let destination: Navigation.Page
    let titles: [String]
    @ContentBuilder let label: () -> Title

    @Environment(Session.self) private var session

    var body: some View {
        Button(action: { session.navigation.show(destination) }, label: label).buttonStyle(.menuRow(dismissesPanel: false, opensPage: true, count: titles.count)).help(
            titles.isEmpty ? Text("Uses shared values") : Text(verbatim: titles.formatted(.list(type: .and))))
    }
}
