private import AppIntents
private import Foundation
internal import HamvarIntents
internal import SwiftUI
private import WidgetKit
private import _AppIntents_SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct Level: View {
    enum Layout {
        case icon
        case percent
        case labeled
        case row
    }

    let device: Snapshot.Device
    let battery: Snapshot.Device.Battery
    let layout: Layout
    var combined = false

    private var tint: Color {
        switch battery.tone {
        case .low: .red
        case .warning: .yellow
        case .normal: .green
        }
    }

    var body: some View {
        let part = combined && battery.id != .enclosure ? nil : battery.id.label
        let name = part.map { String(localized: $0.title) } ?? device.name
        let percentage = battery.level.formatted(.percent.scale(1).precision(.fractionLength(0)))
        let isCharging = battery.charging == true && !battery.stale
        let status = battery.stale ? Text("Last seen at \(percentage)") : isCharging ? Text("\(percentage), charging") : Text(percentage)
        let symbol = Image(systemName: part?.symbol ?? device.symbol).symbolRenderingMode(.hierarchical).accessibilityHidden(true)
        let bolt = Image(systemName: "bolt.fill").foregroundStyle(tint).accessibilityHidden(true)
        Group {
            switch layout {
            case .row:
                HStack {
                    symbol.frame(width: 24)
                    Text(name).lineLimit(1)
                    Spacer()
                    if isCharging { bolt }
                    Text(percentage).font(.callout.weight(.medium))
                    Gauge(value: battery.level, in: 0...100) { Text(name) }.gaugeStyle(.accessoryLinearCapacity).labelsHidden().frame(width: 52).tint(tint).widgetAccentable()
                }.frame(maxHeight: .infinity)
            case .icon, .percent, .labeled:
                VStack(spacing: 3) {
                    Gauge(value: battery.level, in: 0...100) { symbol }.gaugeStyle(.accessoryCircularCapacity).tint(tint).widgetAccentable().overlay(alignment: .bottomTrailing) {
                        if isCharging { bolt.font(.caption2.bold()).padding(2).background(.background, in: .circle) }
                    }
                    if layout != .icon { Text(percentage).font(.callout.weight(.medium)) }
                    if layout == .labeled { Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }.frame(maxWidth: .infinity)
            }
        }.monospacedDigit().opacity(battery.stale ? 0.55 : 1).accessibilityElement(children: .ignore).accessibilityLabel(part == nil ? Text(device.name) : Text("\(device.name) \(name)"))
            .accessibilityValue(status)
    }
}

struct BatteriesView: View {
    @Environment(\.widgetFamily) private var family
    let devices: [Snapshot.Device]

    var body: some View {
        switch family {
        case .systemSmall, .systemMedium:
            let small = family == .systemSmall
            let columns = small ? 2 : 4
            let shown = devices.prefix(4)
            let rows = (shown.count + columns - 1) / columns
            Grid {
                ForEach(0..<rows, id: \.self) { row in
                    GridRow {
                        ForEach(shown.dropFirst(row * columns).prefix(columns)) { device in
                            if let battery = device.battery { Level(device: device, battery: battery, layout: small ? .icon : .percent, combined: true) }
                        }
                    }
                }
            }
        default:
            let list = family != .systemExtraLarge
            let layout = list ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            let readings = devices.lazy.flatMap { device in device.parts.lazy.map { (device, $0) } }.prefix(6)
            layout { ForEach(Array(readings.enumerated()), id: \.offset) { _, item in Level(device: item.0, battery: item.1, layout: list ? .row : .labeled) } }
        }
    }
}

struct DeviceView: View {
    @Environment(\.widgetFamily) private var family
    let device: Snapshot.Device

    private var header: some View {
        HStack {
            let symbol = Label(device.connection.title, systemImage: device.symbol).foregroundStyle(device.connected ? Color.accentColor : .secondary)
            if device.canToggleConnection {
                Button(intent: SetConnectionIntent(device)) { symbol.invalidatableContent() }.accessibilityLabel(device.connected ? "Disconnect" : "Connect").accessibilityValue(
                    device.connection.title)
            } else {
                symbol
            }
            Text(device.name).font(.headline).lineLimit(1).minimumScaleFactor(0.75)
            Spacer(minLength: 0)
            if device.connection == .unavailable { Button(intent: ShowPanelIntent()) { Label("Open Hamvar", systemImage: "arrow.up.forward.app") } }
        }.buttonStyle(.plain).labelStyle(.iconOnly)
    }

    private func choices(_ control: Snapshot.Device.Control, named: Bool) -> some View {
        VStack(alignment: .leading) {
            if named { Text(control.id.localizedStringResource).font(.caption).foregroundStyle(.secondary) }
            HStack(spacing: 2) {
                ForEach(control.choices) { choice in
                    let selected = choice.id == control.selected
                    Button(intent: SetDeviceControlIntent(device, control: control, choice: choice)) {
                        Text(choice.name).font(.caption).lineLimit(1).minimumScaleFactor(0.75).frame(maxWidth: .infinity).invalidatableContent()
                    }.buttonStyle(.bordered).tint(selected ? Color.accentColor : .secondary).disabled(selected).accessibilityAddTraits(selected ? .isSelected : []).help(choice.name)
                }
            }.controlSize(.small)
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(control.id.localizedStringResource))
    }

    var body: some View {
        let compact = family == .systemSmall
        let expanded = !compact && family != .systemMedium
        let named = family == .systemExtraLarge || family == .systemExtraLargePortrait
        let levels = compact ? device.compactParts : device.parts
        VStack(spacing: compact ? 4 : 8) {
            header
            if levels.isEmpty {
                Text(device.connection.title).font(.subheadline).foregroundStyle(.secondary).frame(maxHeight: .infinity)
            } else {
                HStack { ForEach(levels) { battery in Level(device: device, battery: battery, layout: named && battery.id != .unit ? .labeled : .percent, combined: compact) } }.frame(
                    maxHeight: .infinity)
            }
            if expanded {
                ForEach(device.controls) { control in choices(control, named: named || device.controls.count > 1) }
            } else if !compact, levels.count <= 1, let control = device.controls.first {
                choices(control, named: false)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Snapshot.Device {
    fileprivate var parts: [Battery] {
        let separate = batteries.contains { ($0.id == .left || $0.id == .right) && !$0.stale }
        return batteries.filter { reading in
            switch reading.id {
            case .unit: !separate
            case .left, .right: separate || summary != .unit
            case .enclosure: true
            }
        }
    }

    fileprivate var compactParts: [Battery] {
        let enclosure = batteries.first { $0.id == .enclosure && $0.id != summary }
        return [battery, enclosure].compactMap(\.self)
    }
}
