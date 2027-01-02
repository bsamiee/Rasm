private import AppKit
private import Color
private import Containers
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
private import IdentifiedCollections
private import InputMapping
private import Interface
private import Privacy
internal import PrivacyUI
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationPreferences.Battery {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .never: "Never"
        case .whenLow: "When low"
        case .always: "Always"
        }
    }
}

extension PermissionList { func panelPermissions() -> some View { labelStyle(.setting).modifier(Theme.panel.menu.row).environment(\.permissionListStyle, .panel) } }

private struct LoginRow: View {
    @Environment(Session.self) private var session

    var body: some View {
        let login = session.access.login
        SettingRow("Open at login", symbol: "power", needsAttention: login.requiresApproval || login.failure != nil) {
            VStack(alignment: .trailing) { LoginItemControls(login, title: "Open at login").labelsHidden() }
        }.help("Opens the app when you log in")
    }
}

// --- [VIEWS]

struct GrantAdvisory: View {
    @Environment(Session.self) private var session

    var body: some View {
        let access = session.access
        let missing = access.permissions.missing
        let arrivals = access.otherApps.arrivals
        if access.permissions.isSetupFinished, !missing.isEmpty || !arrivals.isEmpty {
            PanelSection(rows: Theme.panel.menu.row) {
                PermissionList(access.permissions, items: missing).labelStyle(.setting).environment(\.permissionListStyle, .panel)
                DeviceAppRows(apps: arrivals)
            }.environment(\.reservesDisclosure, true)
        }
    }
}

struct SetupView: View {
    @Environment(Session.self) private var session

    var body: some View {
        let others = session.access.otherApps.items
        PermissionSetup(session.access.permissions, onFinish: { _ in session.navigation.editors.step(.back) }) {
            MappingImport()
            if !others.isEmpty || !session.access.otherApps.failures.isEmpty { PanelSection("Other device apps", rows: Theme.panel.menu.row) { DeviceAppRows(apps: others) } }
            PanelSection(rows: Theme.panel.menu.row) {
                LoginRow()
                session.access.keyboardService?.failure.map { failure in SettingRow("Background service", symbol: "gearshape", issue: failure) { EmptyView() } }
            }
        }.environment(\.permissionListStyle, .panel)
    }
}

struct SettingsView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @Environment(\.locale) private var locale
    @State private var isRemoving = false
    @State private var isQuitting = false
    @State private var candidate: (target: DocumentReference, original: Preferences, source: DocumentReference?, value: Preferences)?

    var body: some View {
        let store = session.store
        let access = session.access
        @Bindable var preferences = session.settings
        let competing = access.otherApps.competing
        VStack(spacing: spacing.section) {
            PanelSection(rows: Theme.panel.menu.row) {
                LoginRow()
                UpdateSettings(session.updates) { notes in MarkdownView(notes.text, contentType: notes.type, baseURL: notes.location) }.labelStyle(.setting)
            }
            PanelSection(rows: Theme.panel.menu.row) { battery }
            PanelSection(rows: Theme.panel.menu.row) {
                PermissionList(access.permissions).labelStyle(.setting).environment(\.permissionListStyle, .panel)
                access.keyboardService?.failure.map { failure in SettingRow("Background service", symbol: "gearshape", issue: failure) { EmptyView() } }
                Toggle("AppleScript", isOn: $preferences.appleScript).help("Allow scripts to read and change settings.")
                SettingRow("Guided setup", symbol: "list.bullet.clipboard") { Button("Start", action: restartSetup) }.help("Choose features and review the access each one needs")
            }
            if !competing.isEmpty || !access.otherApps.failures.isEmpty { PanelSection("Other device apps", rows: Theme.panel.menu.row) { DeviceAppRows(apps: competing) } }
            MappingImport()
            store.url.map { url in PanelSection(rows: Theme.panel.menu.row) { files(DocumentReference(url)) } }
            PanelSection(rows: Theme.panel.menu.row) { application }
        }.confirmationDialog("Replace the current configuration?", isPresented: Binding(get: { candidate != nil }, set: { shown in candidate = shown ? candidate : nil }), presenting: candidate) {
            incoming in
            AsyncActionButton("Replace Configuration", role: .destructive, run: access.fileAccess, onFailure: { session.report($0) }) {
                let path = try incoming.target.url.localPath
                try FileError.require(store.url?.standardizedFileURL == incoming.target.url && store.value == incoming.original, .changedExternally(path))
                switch incoming.source {
                case nil: try await store.restore()
                case .some: _ = try await store.save({ _ in incoming.value })
                }
            }
        } message: { incoming in
            switch incoming.source {
            case let source?:
                let bindings = incoming.value.snapshot.rules.reduce(0) { $0 + $1.bindings.count }
                Text(
                    "\(source.name) contains \(incoming.value.profiles.named.count) profiles, \(bindings) bindings and \(incoming.value.macros.entries.count) macros. App preferences, permissions and update settings stay on this Mac."
                )
            case nil: Text("Reset \(incoming.target.name) to its original settings. This removes your profiles, bindings and macros from this file.")
            }
        }.confirmationDialog("Remove the background service and the login item, then quit?", isPresented: $isRemoving) {
            AsyncActionButton("Remove and Quit", role: .destructive, run: access.fileAccess, onSuccess: { NSApplication.shared.terminate(nil) }, onFailure: { session.report($0) }) {
                try await session.keyboard.disable()
                try await LaunchdService.mainApp.unregister()
            }
        } message: {
            Text("Your settings stay. To delete the app, move it to the Trash afterwards.")
        }
    }

    private func restartSetup() {
        session.access.permissions.restartSetup()
        session.navigation.present(.setup)
    }

    @ContentBuilder private var battery: some View {
        @Bindable var settings = session.settings
        SettingRow("Battery in the menu bar", symbol: "menubar.rectangle") {
            Picker("Show battery", selection: $settings.battery) { ForEach(ApplicationPreferences.Battery.allCases, id: \.self) { value in Text(value.title).tag(value) } }.labelsHidden().fixedSize()
        }
        if settings.battery != .never {
            @Bindable var store = session.store
            let selected = $store.devices.pinned
            let prompt: LocalizedStringResource = selected.wrappedValue.map { id in store.devices.names[id].map { name in "\(name) (offline)" } ?? "Unavailable device" } ?? "Last used"
            let devices = session.devices.all.elements.filter { !$0.isBuiltIn || $0.kind == .mac }
            SettingRow("Battery device", symbol: "battery.75percent") {
                SearchPicker("Device", devices, selection: .init(selected), prompt: prompt) { PickerOption($0.name, icon: .system($0.symbol)) }
            }.help("Clear the selection to follow the last device you used")
        }
    }

    @ContentBuilder private func files(_ current: DocumentReference) -> some View {
        let store = session.store
        let transfer = session.access.fileAccess
        store.conflict.map { revisions in
            SettingRow("Configuration changed elsewhere", symbol: "doc.badge.ellipsis", needsAttention: true, detail: "The other changes are in use. Your previous edits are available to restore.") {
                Button("Review My Edits…") { candidate = (current, store.value, current, revisions.local) }
            }
        }
        SettingRow("Export configuration", symbol: "square.and.arrow.up") {
            chooser("Export configuration") {
                let file = try await NSSavePanel().selectURL(for: current.url, prompt: "Export", name: current.url.lastPathComponent, level: .popUpMenu, locale: locale)
                _ = try await store.save(to: file)
            }
        }.help("Includes profiles, bindings, macros and device settings. Excludes app preferences, permissions, history and updates.")
        SettingRow("Import configuration", symbol: "square.and.arrow.down") {
            chooser("Import configuration") {
                let file = try await NSOpenPanel().selectURL(
                    for: current.url, prompt: "Import", message: "Review the configuration before replacing \(current.name).", level: .popUpMenu, locale: locale)
                let incoming = try await store.contents(of: file)
                candidate = (current, store.value, DocumentReference(file), incoming)
            }
        }.help("Review profiles, bindings and macros before replacing this configuration")
        SettingRow("Configuration", symbol: "doc.on.doc") {
            Menu {
                ForEach(store.documents) { document in
                    AsyncActionButton(run: transfer, onFailure: { session.report($0) }, action: { try await store.open(document.url) }) {
                        Label(document.name, systemImage: document == current ? "checkmark" : "doc")
                    }.disabled(document == current).help(Text(verbatim: document.url.path(percentEncoded: false)))
                }
                Divider()
                AsyncActionButton("Open configuration…", run: transfer, onFailure: { session.report($0) }) {
                    try await store.open(NSOpenPanel().selectURL(for: current.url, prompt: "Open", level: .popUpMenu, locale: locale))
                }
                AsyncActionButton("New configuration…", run: transfer, onFailure: { session.report($0) }) {
                    try await store.open(NSSavePanel().selectURL(for: current.url, prompt: "Create", level: .popUpMenu, locale: locale), creating: .matching(nil))
                }
                Divider()
                RestoreMenu(run: transfer) { version in
                    let previous = try await store.contents(of: version.url)
                    candidate = (current, store.value, DocumentReference(version.url), previous)
                }
                Menu("Forget Recent Configuration") { ForEach(store.documents.filter { $0 != current }) { document in Button(document.name) { store.forget(document) } } }.disabled(
                    store.documents.allSatisfy { $0 == current })
                Button("Reset configuration…", role: .destructive) { candidate = (current, store.value, nil, Preferences()) }
            } label: {
                Text(verbatim: current.name)
            }.fixedSize().disabled(transfer.isRunning).accessibilityLabel("Configuration")
        }.help("Open, create or reset a configuration")
    }

    @ContentBuilder private var application: some View {
        let app = AppIdentity.current
        let name = AppIdentity.displayName
        SettingRow("\(name)", symbol: "computermouse") {
            (app.version ?? app.build).map { version in Text(verbatim: version).monospacedDigit().foregroundStyle(.secondary).help(app.build.map { Text("Build \($0)") } ?? Text("Version")) }
        }
        let quit: LocalizedStringResource = "Quit \(name)"
        let reason: LocalizedStringResource = "Stops every binding and returns each device to its own values"
        SettingRow(quit, symbol: Theme.panel.symbols.close.name) {
            let terminate = { NSApplication.shared.terminate(nil) }
            let confirm = { isQuitting = true }
            let action = session.store.imported?.global.confirmsQuit == true ? confirm : terminate
            Button("Quit", action: action).confirmationDialog(Text(quit), isPresented: $isQuitting) {
                Button("Quit", action: terminate)
            } message: {
                Text(reason)
            }
        }.help(Text(reason))
        SettingRow("Remove \(name)", symbol: Theme.panel.symbols.delete.name) { Button("Remove…", role: .destructive) { isRemoving = true } }
    }

    private func chooser(_ title: LocalizedStringResource, choose: @escaping @MainActor () async throws(any Error) -> Void) -> some View {
        AsyncActionButton(run: session.access.fileAccess, onFailure: session.report, action: choose) { Image(systemName: "ellipsis").accessibilityLabel(Text(title)) }
    }

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PermissionListStyle {
    fileprivate static let panel = Self(
        details: .text, symbols: [.granted: .system("checkmark")], settingsTitle: "Open Settings", granted: AnyShapeStyle(.theme(.secondary)), attention: AnyShapeStyle(.theme(.info)))
}
