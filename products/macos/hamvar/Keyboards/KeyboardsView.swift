private import Color
private import HamvarKeyboardProtocol
private import IdentifiedCollections
private import Interface
private import Keyboard
internal import SwiftUI
private import Tagged

// --- [VIEWS] ---------------------------------------------------------------------------

struct KeyboardsView: View {
    private struct Layout: Identifiable {
        let id: KeyboardReport.StandardType

        var title: String {
            switch id {
            case .ansi: "ANSI"
            case .iso: "ISO"
            case .jis: "JIS"
            }
        }
    }

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        @Bindable var store = session.store
        let settings = $store.preferences.keyboard
        let keyboards = session.devices.all.filter { $0.kind == .keyboard }
        VStack(spacing: spacing.section) {
            PanelSection {
                SettingRow("Remap", symbol: "keyboard", attention: settings.wrappedValue.remap && !session.keyboard.connected) { Toggle("Remap", isOn: settings.remap).labelsHidden() }.help(
                    "Use key bindings on selected keyboards. Turning this off returns them to macOS.")
                if settings.wrappedValue.remap {
                    if !session.keyboard.enabled {
                        GrantRows(grants: [.background])
                    } else if session.access.keyboardBusy, session.access.otherApps.running(.karabiner) {
                        let app = DeviceApps.App.karabiner
                        SettingRow("\(app.identity.name)", symbol: app.symbol, attention: true) { AsyncActionButton("Quit") { await session.access.otherApps.quit(app, in: session) } }.help(
                            "Key bindings can start once this app releases the keyboards.")
                    } else if !session.keyboard.unavailable.isEmpty {
                        SettingRow("Keyboard unavailable", symbol: "exclamationmark.triangle", attention: true) { Button("Retry", action: session.keyboard.retry) }
                    }
                } else if session.keyboard.enabled {
                    SettingRow("Background service", symbol: "gearshape") { AsyncActionButton("Unregister") { await session.keyboard.disable() } }.help(
                        "Remove the keyboard service from Login Items. Remap will need approval again.")
                }
            }
            if !keyboards.isEmpty { PanelSection { ForEach(keyboards) { device in keyboard(device, options: settings[dynamicMember: \.[device.id]]) } } }
            PanelSection {
                SettingRow("Layout", symbol: "keyboard") {
                    TabRow("Keyboard layout", KeyboardReport.StandardType.allCases.map(Layout.init), selection: settings.layout) { PickerOption($0.title) }.buttonSizing(.fitted)
                }.help("The virtual keyboard reports this layout so keys type as printed.")
            }
            PanelSection {
                Toggle("Before login", isOn: settings.beforeLogin).panelRow().disabled(!settings.wrappedValue.remap).help("Apply keyboard bindings that need no user session at the login window.")
                Toggle("Keys with no device", isOn: settings.keysWithoutDevice).panelRow().help(
                    "Use Input Monitoring for keys from devices the service cannot open. This option cannot read password fields or physical Caps Lock.")
                if settings.wrappedValue.keysWithoutDevice, !session.access.monitorsInput { GrantRows(grants: [.input]) }
            }
        }
    }

    @ViewBuilder private func keyboard(_ device: Device, options: Binding<KeyboardOptions>) -> some View {
        let available = device.isConnected && !device.registryIDs.isEmpty && !session.keyboard.unavailable.contains(device.id)
        let active = session.keyboard.isActive(device.id)
        let control = Toggle(isOn: options.enabled) {
            HStack {
                Glyph(.system(device.symbol)).alignedColumn(0).foregroundStyle(.theme(active ? .accent : .secondary))
                Text(device.name).lineLimit(1)
            }
        }.help(available ? (active ? "Key bindings are active on this keyboard." : "Turn on Remap and this keyboard to use its bindings.") : "This keyboard is unavailable.")
        if available {
            DisclosureGroup {
                Toggle("Caps Lock light", systemImage: "capslock.fill", isOn: options.managesLight).panelRow(.detail)
                Toggle("Swap ISO keys", systemImage: "arrow.left.arrow.right", isOn: options.swapsISO).panelRow(.detail).help("Swap the keys to the left of 1 and Z on an ISO keyboard.")
                if !device.isBuiltIn {
                    Toggle("Treat as built in", systemImage: "laptopcomputer", isOn: options.treatsAsBuiltIn).panelRow(.detail)
                    Toggle("Built-in keyboard off", systemImage: "keyboard.chevron.compact.down", isOn: options.disablesBuiltIn).panelRow(.detail).help(
                        "Disable the built-in keyboard while this keyboard is active.")
                }
            } label: {
                control
            }.panelRow(.device)
        } else {
            control.disabled(true).panelRow(.device)
        }
    }
}
