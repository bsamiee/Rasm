internal import Color
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct ProfilesView: View {
    @Environment(Session.self) private var session
    @State private var creating = false

    var body: some View {
        let store = session.store
        let named = store.preferences.profiles.named
        let devices = session.devices.all.filter(\.isPointing)
        if !devices.isEmpty {
            PanelSection {
                ForEach(devices) { device in
                    let assignment = Binding(get: { store.preferences.profiles.profile(for: device.id) }, set: { store.preferences.profiles.assign($0, to: device.id) })
                    let assigned = assignment.wrappedValue.flatMap { named[id: $0] }
                    LabeledContent {
                        PopUpPicker("Profile for \(device.name)", selection: assignment) {
                            ForEach(named) { profile in Text(profile.name) }
                            Text("None").tag(Profile.ID?.none)
                        } label: {
                            if let assigned { Text(assigned.name).lineLimit(1) } else { Image(systemName: "minus").textRole(.caption).foregroundStyle(.secondary).accessibilityHidden(true) }
                        }.fixedSize(horizontal: false, vertical: true).disabled(named.isEmpty).accessibilityValue(assigned?.name ?? String(localized: "Shared values")).help(
                            assigned?.name ?? String(localized: "Uses shared values"))
                    } label: {
                        Label {
                            Text(device.name).lineLimit(1).foregroundStyle(.theme(device.connection == .away ? .muted : .primary))
                        } icon: {
                            device.statusGlyph
                        }.help(device.detail)
                    }.panelRow(.device)
                }
            }
        }
        PanelSection {
            ForEach(named) { profile in OverrideRow(destination: .profile(profile.id), titles: profile.settings.titles) { Label(profile.name, systemImage: "slider.horizontal.2.square").lineLimit(1) }
            }
            if creating {
                NameField(title: "New Profile", value: "", editing: $creating) { name in
                    let id = store.preferences.profiles.create(name)
                    session.navigation.show(.profile(id))
                }.panelRow()
            } else {
                Button {
                    creating = true
                } label: {
                    Label("New Profile", systemImage: "plus").foregroundStyle(.secondary)
                }.buttonStyle(.menuRow(dismissesPanel: false))
            }
        }
    }
}

struct ProfileTitle: View {
    let id: Profile.ID

    @Environment(Session.self) private var session
    @State private var renaming = false

    var body: some View {
        let store = session.store
        if let profile = store.preferences.profiles.named[id: id] {
            if renaming {
                NameField(title: "Name", value: profile.name, editing: $renaming) { store.preferences.profiles.rename(id, to: $0) }.id(id)
            } else {
                HStack {
                    Text(profile.name).fontWeight(.semibold).lineLimit(1).helpWhenTruncated(Text(profile.name)).accessibilityHeading(.h1)
                    Menu("Profile", systemImage: "ellipsis.circle") {
                        Button("Rename") { renaming = true }
                        RestoreMenu(profile: id)
                        Button("Delete", systemImage: "trash", role: .destructive) { store.preferences.profiles.remove(id) }.help("Assigned devices return to shared values")
                    }.menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
                }
            }
        }
    }
}

struct RestoreMenu: View {
    @Environment(Session.self) private var session
    var profile: Profile.ID?

    var body: some View {
        let store = session.store
        let points = store.restorePoints
        Menu("Restore") {
            ForEach(points, id: \.self) { point in
                let name = point.deletingPathExtension().lastPathComponent
                AsyncActionButton(onFailure: { session.report($0) }, action: { () async throws(SettingsStore.Failure) in try await store.restore(profile: profile, from: point) }) {
                    if let date = try? Date.ISO8601FormatStyle.fractionalISO8601.parse(name) {
                        Text(date, format: .dateTime.month().day().hour().minute().second().secondFraction(.fractional(3)))
                    } else {
                        Text(verbatim: name)
                    }
                }
            }
        }.disabled(points.isEmpty)
    }
}

struct NameField: View {
    let title: LocalizedStringResource
    let value: String
    @Binding var editing: Bool
    var allowsEmpty = false
    let commit: (String) -> Void

    @State private var draft: String?
    @FocusState private var focused: Bool

    var body: some View {
        let text = Binding(get: { draft ?? value }, set: { draft = $0 })
        TextField(text: text) { Text(title) }.focused($focused).onAppear { focused = true }.onChange(of: value) { editing = false }.onSubmit { focused = false }.onChange(of: focused) { _, active in
            let name = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let save = !active && editing && (allowsEmpty || !name.isEmpty) && name != value ? commit : nil
            editing = editing && active
            save?(name)
        }.onFieldKey([.escape], phases: .down) { _ in
            editing = false
            return true
        }
    }
}

struct OverrideRow<Content: View>: View {
    let destination: Navigation.Page
    let titles: [String]
    @ContentBuilder var label: () -> Content
    @Environment(Session.self) private var session

    var body: some View {
        Button {
            session.navigation.show(destination)
        } label: {
            HStack {
                label()
                Spacer()
                Text(titles.count, format: .number).monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "chevron.forward").textRole(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }.buttonStyle(.menuRow(dismissesPanel: false)).help(titles.isEmpty ? String(localized: "Uses shared values") : titles.formatted(.list(type: .and)))
    }
}
