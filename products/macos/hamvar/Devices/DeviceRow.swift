internal import Color
internal import Foundation
internal import HIDDevices
internal import Host
internal import Interface
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct DeviceRow: View {
    let device: Device

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @State private var request = ActionRun()
    @State private var expanded = false
    @State private var renaming = false
    @State private var hovered = false

    var body: some View {
        let battery = device.battery
        let hasDetails =
            device.connection != .away && (device.kind == .mac || battery != nil || device.hosts?.hosts.isEmpty == false || device.firmware != nil || device.onboard != nil || device.listening != nil)
        Group {
            if hasDetails {
                DisclosureGroup(isExpanded: $expanded) {
                    DeviceDetails(device: device, request: request)
                } label: {
                    header(battery: battery, expandable: true)
                }
            } else {
                HStack(spacing: theme.spacing.xs) {
                    DisclosureSpace()
                    header(battery: battery, expandable: false)
                }
            }
        }.panelRow(.device).onChange(of: hasDetails) { _, available in expanded = available && expanded }
    }

    private func header(battery: Battery?, expandable: Bool) -> some View {
        HStack(spacing: theme.spacing.md) {
            connection.alignedColumn(0, alignment: .center)
            if renaming {
                NameField(title: "Name", value: device.name, editing: $renaming, allowsEmpty: true) { name in
                    session.store.preferences.devices.rename(device.id, to: name == device.record.title ? "" : name)
                }.help("Clear the name to use the original")
            } else if expandable {
                Button {
                    expanded.toggle()
                } label: {
                    summary(battery).contentShape(.rect)
                }.buttonStyle(.plain).accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            } else {
                summary(battery)
            }
        }.contentShape(.rect).contextMenu { actions }.help(hint).onHoverIntent(isPaused: !device.isPointing || !device.isConnected) { hovered = $0 }
    }

    private var hint: Text {
        let reading = hovered && device.isConnected ? session.motion.readings[device.id] : nil
        return switch reading {
        case let current? where current.isHeld: current.heldBy.map { Text("Changed by \($0) and restored") } ?? Text("An external change was restored")
        default: reading?.failure.map { Text(verbatim: $0) } ?? device.detail
        }
    }

    private func summary(_ battery: Battery?) -> some View {
        HStack(spacing: theme.spacing.sm) {
            Text(device.name).lineLimit(1).alignedColumn(1, width: .filling).opacity(device.connection == .away ? theme.controls.disabledOpacity : 1)
            if let battery {
                let low = session.store.preferences.devices.alerts(for: device.id, battery: battery).low
                let stale = device.connection == .away || battery.isStale
                let charging = !stale && battery.charging == true
                Group {
                    Text(battery.percent).monospacedDigit().textRole(.callout).alignedColumn(2, alignment: .trailing)
                    Glyph(
                        .system(charging ? "battery.100percent.bolt" : "battery.100percent", variableValue: battery.level / 100), size: theme.menu.rowHeight - theme.spacing.lg,
                        label: charging ? Text("Charging") : Text("Battery")
                    ).foregroundStyle(.theme(battery.tone(low: low))).alignedColumn(3, alignment: .trailing)
                }.opacity(stale ? theme.controls.disabledOpacity : 1).help(stale ? Text("Last reading \(battery.date, style: .relative) ago") : Text(battery.title(for: device)))
            }
        }
    }

    @ViewBuilder private var connection: some View {
        if device.canToggleConnection, let pairing = device.pairing {
            AsyncActionButton(run: request) { () async throws(HostError) in
                try await session.devices.setConnected(!pairing.isConnected, for: device.id)
            } label: {
                device.statusGlyph
            }.buttonStyle(.plain).accessibilityLabel(pairing.isConnected ? Text("Disconnect \(device.name)") : Text("Connect \(device.name)")).help(pairing.isConnected ? "Disconnect" : "Connect")
        } else {
            device.statusGlyph
        }
    }

    @ViewBuilder private var actions: some View {
        let store = session.store
        Toggle(
            "Show in the menu bar",
            isOn: Binding(
                get: { store.preferences.devices.menu == .device(device.id) && store.preferences.menuBattery != .never },
                set: { showing in
                    var settings = store.preferences
                    settings.menuBattery = showing && settings.app.battery == .never ? .always : settings.app.battery
                    settings.devices.menu = showing ? .device(device.id) : .off
                    store.preferences = settings
                }))
        if device.isPaired { Toggle("Connect first", isOn: Binding(get: { store.preferences.devices.favorite == device.id }, set: { store.preferences.devices.favorite = $0 ? device.id : nil })) }
        if device.kind != .mac {
            Divider()
            Button("Rename") { renaming = true }
            if device.isPaired { AsyncActionButton("Forget", role: .destructive, run: request) { () async throws(HostError) in try await session.devices.forget(device.id) } }
        }
    }
}

struct DisclosureSpace: View {
    @Environment(\.disclosureSymbol) private var symbol
    @Environment(\.theme) private var theme

    var body: some View { Artwork.symbol(symbol).font(theme.typography.caption).padding(.horizontal, theme.spacing.xs).hidden().accessibilityHidden(true) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Device {
    @MainActor var statusGlyph: some View {
        let tone: SolvedColorScheme.Role =
            switch connection {
            case .away: .muted
            case .connected: isBuiltIn || kind == .mac ? .primary : .accent
            case .nearby: .primary
            }
        return Glyph(.system(symbol), label: detail).foregroundStyle(.theme(tone))
    }

    @MainActor var detail: Text {
        switch (connection, lastSeen) {
        case (.away, let date?): Text("Out of reach, seen \(date, style: .relative) ago")
        case (.away, nil): Text("Out of reach")
        case _ where isBuiltIn && kind != .mac: Text("Built into this Mac")
        case (.nearby, _): Text("\(name) is nearby")
        case (.connected, _): Text("\(name) is connected")
        }
    }
}
