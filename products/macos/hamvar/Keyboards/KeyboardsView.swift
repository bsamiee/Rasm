private import Color
private import Files
private import Hosting
private import IdentifiedCollections
private import InputMapping
private import Interface
private import Keyboard
private import Privacy
private import PrivacyUI
internal import SwiftUI
private import Tagged

// --- [VIEWS] ---------------------------------------------------------------------------

struct KeyboardsView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        @Bindable var store = session.store
        let settings = $store.keyboard
        let profile = store.imported?.current?.options
        let keyboards = session.devices.all.filter { $0.kind == .keyboard }
        let pointers = session.devices.all.filter { $0.kind == .mouse || $0.kind == .controller }
        VStack(spacing: spacing.section) {
            PanelSection {
                SettingRow("Remap", symbol: "keyboard", needsAttention: settings.wrappedValue.remap && !session.keyboard.connected) { Toggle("Remap", isOn: settings.remap).labelsHidden() }.help(
                    "Use key bindings on selected keyboards. Turning this off returns them to macOS.")
                switch session.keyboard.banner(remap: settings.wrappedValue.remap, endpoint: session.access.keyboardService) {
                case .approval(let service):
                    PermissionList(session.access.permissions, items: session.access.permissions.items.filter { $0.permission.id == .launchdJob(service.label) }).panelPermissions()
                case .failed(let error): SettingRow("Background service", symbol: "gearshape", issue: error) { EmptyView() }
                case .unavailable: SettingRow("Keyboard unavailable", symbol: "exclamationmark.triangle", needsAttention: true) { Button("Retry", action: session.keyboard.retry) }
                case .unregister:
                    SettingRow("Background service", symbol: "gearshape") { AsyncActionButton("Unregister", onFailure: { session.report($0) }) { try await session.keyboard.disable() } }.help(
                        "Remove the keyboard service from Login Items. Remap will need approval again.")
                case nil: EmptyView()
                }
                if settings.wrappedValue.remap, session.access.otherApps.running(.karabiner) { DeviceAppRows(apps: [.karabiner]) }
            }
            if !keyboards.isEmpty { PanelSection { ForEach(keyboards) { device in keyboard(device, options: options(of: device, in: settings, under: profile)) } } }
            if !pointers.isEmpty {
                PanelSection {
                    ForEach(pointers) { device in
                        let enabled = options(of: device, in: settings, under: profile).enabled[omitting: settings.wrappedValue.includes(device, under: profile)]
                        Toggle(device.name, systemImage: device.symbol, isOn: enabled).modifier(RowMetrics.device).help(
                            "Route this device through the keyboard service for combined pointer and keyboard bindings.")
                    }
                }
            }
            PanelSection {
                SettingRow("Layout", symbol: "keyboard") {
                    TabRow("Keyboard layout", KeyboardReport.StandardType.allCases, selection: .init(settings.layout)) { PickerOption(String(localized: $0.title)) }.buttonSizing(.fitted)
                }.help("The virtual keyboard reports this layout so keys type as printed.")
            }
            PanelSection {
                Toggle("Before login", isOn: settings.beforeLogin).modifier(Theme.panel.menu.row).disabled(!settings.wrappedValue.remap).help(
                    "Apply keyboard bindings that need no user session at the login window.")
                Toggle("Keys with no device", isOn: settings.keysWithoutDevice).modifier(Theme.panel.menu.row).help(
                    "Use Input Monitoring for keys from devices the service cannot open. This option cannot read password fields or physical Caps Lock.")
                if settings.wrappedValue.keysWithoutDevice, session.access.permissions[.listenEvent] != .granted {
                    PermissionList(session.access.permissions, items: session.access.permissions.items.filter { $0.permission == .listenEvent }).panelPermissions()
                }
            }
        }
    }

    private func options(of device: Device, in settings: Binding<KeyboardSettings>, under profile: MappingDocument.Profile.Options?) -> Binding<KeyboardRemapper.Device.Options> {
        Binding(get: { settings.wrappedValue[device, under: profile] }, set: { settings.wrappedValue[device, under: profile] = $0 })
    }

    @ViewBuilder private func keyboard(_ device: Device, options: Binding<KeyboardRemapper.Device.Options>) -> some View {
        let available = device.isConnected && !device.registryIDs.isEmpty && !session.keyboard.unavailable.contains(device.id)
        let active = session.keyboard.isActive(device.id)
        let included = session.store.keyboard.includes(device, under: session.store.imported?.current?.options)
        let control = Toggle(isOn: options.enabled[omitting: included]) {
            HStack {
                Glyph(.system(device.symbol)).alignedColumn(0).foregroundStyle(.theme(active ? .accent : .secondary))
                Text(device.name).lineLimit(1)
            }
        }.help(available ? (active ? "Key bindings are active on this keyboard." : "Turn on Remap and this keyboard to use its bindings.") : "This keyboard is unavailable.")
        OutlineRow {
            available
                ? Group {
                    Toggle("Caps Lock light", systemImage: "capslock.fill", isOn: options.managesLight).modifier(RowMetrics.detail)
                    Toggle("Swap ISO keys", systemImage: "arrow.left.arrow.right", isOn: options.swapsISO).modifier(RowMetrics.detail).help("Swap the keys to the left of 1 and Z on an ISO keyboard.")
                    Toggle("Skip vendor keys", systemImage: "nosign", isOn: options.ignoresVendorEvents).modifier(RowMetrics.detail).help(
                        "Ignore events outside the standard keys of a keyboard Apple did not make.")
                    if !device.isBuiltIn {
                        Toggle("Treat as built in", systemImage: "laptopcomputer", isOn: options.treatsAsBuiltIn).modifier(RowMetrics.detail)
                        Toggle("Built-in keyboard off", systemImage: "keyboard.chevron.compact.down", isOn: options.disablesBuiltIn).modifier(RowMetrics.detail).help(
                            "Disable the built-in keyboard while this keyboard is active.")
                    }
                } : nil
        } label: {
            control.disabled(!available)
        }.modifier(RowMetrics.device)
    }
}
