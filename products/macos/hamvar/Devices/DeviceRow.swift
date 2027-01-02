internal import Color
private import Files
internal import Foundation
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
    @State private var isExpanded = false
    @State private var isRenaming = false
    @State private var isHovered = false

    var body: some View {
        let battery = device.battery
        let hasDetails = device.connection != .away && (device.kind == .mac || battery != nil || device.firmwareVersion != nil || !device.controls.isEmpty)
        OutlineRow(isExpanded: $isExpanded) {
            hasDetails ? DeviceDetails(device: device, request: request) : nil
        } label: {
            HStack(spacing: theme.spacing.md) {
                connection.alignedColumn(0, alignment: .center)
                switch isRenaming {
                case true: name
                case false: summary(battery, isExpandable: hasDetails)
                }
            }.contentShape(.rect).contextMenu { actions }.help(hint).onHoverIntent(isPaused: !device.isPointing || !device.isConnected) { isHovered = $0 }
        }.modifier(RowMetrics.device).onChange(of: hasDetails) { _, available in isExpanded = available && isExpanded }
    }

    private var name: some View {
        let names = session.store.devices.names
        return EditableCell(Text(verbatim: device.record.title), value: Binding(get: { names[device.id] ?? "" }, set: { session.store.devices.rename(device.id, to: $0) }), isEditing: $isRenaming)
            .help("Clear the name to use the original")
    }

    private func summary(_ battery: Battery?, isExpandable: Bool) -> some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: theme.spacing.sm) {
                Text(verbatim: device.name).lineLimit(1).alignedColumn(1, width: .filling).opacity(device.connection == .away ? theme.controls.disabledOpacity : 1)
                battery.map { BatterySummary(device: device, battery: $0) }
            }.contentShape(.rect)
        }.buttonStyle(.plain).allowsHitTesting(isExpandable).accessibilityRemoveTraits(isExpandable ? [] : .isButton).accessibilityValue(
            isExpanded ? Text("Expanded") : Text("Collapsed"), isEnabled: isExpandable)
    }

    private var hint: Text {
        let reading = isHovered && device.isConnected ? session.motion.readings[device.id] : nil
        let replaced = reading?.wasReplaced == true ? Text("An external change was restored") : nil
        return replaced ?? reading?.failures.values.first.map { Text(verbatim: $0.localizedDescription) } ?? device.detail
    }

    @ViewBuilder private var connection: some View {
        switch device.connectionTarget {
        case let target?:
            let (title, help): (Text, Text) = target ? (Text("Connect \(device.name)"), Text("Connect")) : (Text("Disconnect \(device.name)"), Text("Disconnect"))
            AsyncActionButton(run: request) { () async throws(HostError) in
                try await session.devices.setConnected(target, for: device.id)
            } label: {
                device.statusGlyph
            }.buttonStyle(.plain).accessibilityLabel(title).help(help)
        case nil: device.statusGlyph
        }
    }

    @ViewBuilder private var actions: some View {
        let (store, settings, id) = (session.store, session.settings, device.id)
        let isShown = Binding(
            get: { store.devices.pinned == id && settings.battery != .never }, set: { showing in (store.devices.pinned, settings.battery) = (showing ? id : nil, settings.battery.showing(showing)) })
        let isFavorite = Binding(get: { store.devices.favorite == id }, set: { store.devices.favorite = $0 ? id : nil })
        let isAccessory = device.kind != .mac
        Toggle("Show in the menu bar", isOn: isShown)
        device.isPaired ? Toggle("Connect first", isOn: isFavorite) : nil
        isAccessory ? Divider() : nil
        isAccessory ? Button("Rename") { isRenaming = true } : nil
        isAccessory && device.isPaired ? AsyncActionButton("Forget", role: .destructive, run: request) { () async throws(HostError) in try await session.devices.forget(id) } : nil
    }
}

private struct BatterySummary: View {
    let device: Device
    let battery: Battery

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme

    var body: some View {
        let low = session.store.devices.alerts(for: device.id, battery: battery).low
        let isCurrent = device.connection != .away && !battery.isStale
        let (label, hint): (Text, Text) =
            switch (isCurrent, battery.isCharging) {
            case (false, _): (Text("Battery"), Text("Last reading \(battery.date, style: .relative) ago"))
            case (true, true?): (Text("Charging"), Text(verbatim: battery.title(for: device)))
            case (true, false?), (true, nil): (Text("Battery"), Text(verbatim: battery.title(for: device)))
            }
        Group {
            Text(verbatim: battery.percent).monospacedDigit().textRole(.callout).alignedColumn(2, alignment: .trailing)
            Glyph(.system(battery.symbol, variableValue: battery.fraction), size: theme.menu.rowHeight - theme.spacing.lg, label: label).foregroundStyle(.theme(battery.tone(low: low))).alignedColumn(
                3, alignment: .trailing)
        }.opacity(isCurrent ? 1 : theme.controls.disabledOpacity).help(hint)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Device {
    @MainActor var statusGlyph: some View {
        let tone: SolvedColorScheme.Role =
            switch entry.connection {
            case .away: .muted
            case .connected: entry.isBuiltIn || entry.kind == .mac || entry.kind.isMobile ? .primary : .accent
            case .nearby: .primary
            }
        return Glyph(.system(symbol), label: detail).foregroundStyle(.theme(tone))
    }

    @MainActor var detail: Text {
        switch (entry.connection, entry.lastSeen) {
        case (.away, let date?): Text("Out of reach, seen \(date, style: .relative) ago")
        case (.away, nil): Text("Out of reach")
        case _ where entry.isBuiltIn && entry.kind != .mac: Text("Built into this Mac")
        case (.nearby, _): Text("\(name) is nearby")
        case (.connected, _): Text("\(name) is connected")
        }
    }
}
