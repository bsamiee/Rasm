internal import AppKit
internal import Color
private import Encoding
internal import Foundation
internal import Hosting
private import IdentifiedCollections
internal import Interface
internal import ServiceManagement
private import Sparkle
internal import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

struct SettingRow<Content: View>: View {
    private let title: LocalizedStringResource
    private let symbol: String
    private let attention: Bool
    private let content: Content

    init(_ title: LocalizedStringResource, symbol: String, attention: Bool = false, @ContentBuilder content: () -> Content) {
        (self.title, self.symbol, self.attention, self.content) = (title, symbol, attention, content())
    }

    var body: some View {
        LabeledContent {
            content
        } label: {
            HStack {
                Glyph(.system(symbol)).alignedColumn(0).foregroundStyle(.theme(attention ? .info : .secondary))
                Text(title)
            }
        }.panelRow()
    }
}

struct LoginRow: View {
    @Environment(Session.self) private var session

    var body: some View {
        @Bindable var store = session.store
        let access = session.access
        let enabled = store.preferences.app.openAtLogin
        let approval = enabled && access.login == .requiresApproval
        let retry = !access.needsSetup && !access.changingLogin && access.login.map { enabled != ($0 == .enabled || $0 == .requiresApproval) } == true
        SettingRow("Open at login", symbol: "power", attention: approval || retry) {
            HStack {
                if approval {
                    Button("Allow", action: LaunchdService.openSettings).help("Allow this app in Login Items")
                } else if retry {
                    AsyncActionButton("Retry") { await access.applyLogin(store.preferences.app.openAtLogin, in: session) }.accessibilityLabel("Retry login item change")
                }
                Toggle("Open at login", isOn: $store.preferences.app.openAtLogin).labelsHidden().disabled(access.changingLogin)
            }
        }
    }
}

struct SettingsView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var resetting = false

    var body: some View {
        @Bindable var store = session.store
        let transfer = session.access.fileAccess
        let name = NSRunningApplication.current.localizedName ?? ProcessInfo.processInfo.processName
        VStack(spacing: spacing.section) {
            PanelSection {
                LoginRow()
                SettingRow("Check for updates", symbol: "arrow.triangle.2.circlepath") { Toggle("Check for updates", isOn: $store.preferences.app.checksForUpdates).labelsHidden() }.help(
                    "Looks for a new signed release once a day"
                ).contextMenu { checkNow }.accessibilityActions { checkNow }
                SettingRow("Install updates", symbol: "arrow.down.circle") { Toggle("Install updates", isOn: $store.preferences.app.installsUpdates).labelsHidden() }.disabled(
                    !store.preferences.app.checksForUpdates
                ).help("Installs automatically discovered releases when the panels close")
                UpdateRow()
            }
            PanelSection {
                SettingRow("Battery in the menu bar", symbol: "menubar.rectangle") {
                    Menu {
                        Picker("Show battery", selection: $store.preferences.menuBattery) { ForEach(AppSettings.Battery.allCases, id: \.self) { value in Text(value.title).tag(value) } }
                        if store.preferences.menuBattery != .never {
                            let devices = session.devices.all.filter { !$0.isBuiltIn || $0.kind == .mac }
                            Picker("Device", selection: $store.preferences.devices.menu) {
                                Text("Last used").tag(DeviceSettings.Menu.lastUsed)
                                ForEach(devices) { device in Label(device.name, systemImage: device.symbol).tag(DeviceSettings.Menu.device(device.id)) }
                                if case .device(let id) = store.preferences.devices.menu, !devices.contains(where: { $0.id == id }) {
                                    Text(verbatim: store.preferences.devices.names[id] ?? String(localized: "Unavailable device")).tag(DeviceSettings.Menu.device(id)).disabled(true)
                                }
                            }
                        }
                    } label: {
                        Text(store.preferences.menuBattery.title)
                    }.fixedSize().accessibilityLabel("Battery in the menu bar").accessibilityValue(Text(store.preferences.menuBattery.title))
                }.help("Choose when to show the battery and which device to follow")
            }
            PanelSection { GrantRows(grants: Access.Grant.allCases) }
            PanelSection {
                SettingRow("Export settings", symbol: "square.and.arrow.up") {
                    AsyncActionButton(
                        run: transfer,
                        action: {
                            let panel = NSSavePanel()
                            panel.nameFieldStringValue = store.url.lastPathComponent
                            panel.prompt = String(localized: "Export")
                            try await choose(panel, applying: store.export(to:))
                        }
                    ) { Image(systemName: "ellipsis").accessibilityLabel("Export settings") }
                }.help("Every setting and binding in one file")
                SettingRow("Import settings", symbol: "square.and.arrow.down") {
                    Menu {
                        AsyncActionButton("Import settings…", run: transfer) {
                            let panel = NSOpenPanel()
                            panel.prompt = String(localized: "Import")
                            panel.message = String(localized: "Replace all settings and bindings in \(store.url.lastPathComponent) with the selected file.")
                            try await choose(panel, applying: store.importSettings(from:))
                        }
                        Section("Configurations") {
                            ForEach(store.configurations, id: \.self) { url in
                                AsyncActionButton(run: transfer, action: { try await store.select(url) }) {
                                    Label(url.deletingPathExtension().lastPathComponent, systemImage: url == store.url ? "checkmark" : "doc")
                                }.disabled(url == store.url).help(Text(verbatim: url.path(percentEncoded: false)))
                            }
                            AsyncActionButton("Open configuration…", run: transfer) { try await choose(NSOpenPanel(), applying: store.select(_:)) }
                            AsyncActionButton("New configuration…", run: transfer) {
                                let panel = NSSavePanel()
                                panel.prompt = String(localized: "Create")
                                try await choose(panel, applying: store.create(at:))
                            }
                        }
                        RestoreMenu()
                        Button("Reset settings…", role: .destructive) { resetting = true }
                    } label: {
                        Image(systemName: "ellipsis").accessibilityLabel("Import settings and manage configurations")
                    }.menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().disabled(transfer.isRunning)
                }.help("Replaces every setting from a file")
            }
            PanelSection {
                SettingRow("\(name)", symbol: "computermouse") {
                    let app = AppIdentity.current
                    if let version = app.version ?? app.build { Text(verbatim: version).monospacedDigit().foregroundStyle(.secondary).help(app.build.map { Text("Build \($0)") } ?? Text("Version")) }
                }
                SettingRow("Quit \(name)", symbol: "xmark") { Button("Quit") { NSApplication.shared.terminate(nil) } }.help("Stops every binding and returns each device to its own values")
            }
        }.confirmationDialog("Reset every setting and binding?", isPresented: $resetting) { Button("Reset settings", role: .destructive, action: store.reset) }
    }

    private var checkNow: some View {
        let presentation = session.updates.presentation
        return Button("Check Now") { presentation.updater?.checkForUpdates() }.disabled(!presentation.canCheckForUpdates)
    }

    private func choose(_ panel: NSSavePanel, applying operation: @MainActor (URL) async throws(SettingsStore.Failure) -> Void) async throws(SettingsStore.Failure) {
        let location = session.store.url
        panel.allowedContentTypes = [.json]
        panel.directoryURL = location.deletingLastPathComponent()
        switch await panel.begin() {
        case .OK where !Task.isCancelled:
            try SettingsStore.Failure.require(session.store.url == location, .editedDuringOperation(location))
            try await operation(SettingsStore.Failure.require(panel.url, or: .missingFile(location)))
        default: break
        }
    }
}
