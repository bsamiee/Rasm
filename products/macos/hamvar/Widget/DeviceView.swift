private import Algorithms
private import AppIntents
private import Color
private import Foundation
internal import HamvarIntents
private import Host
internal import SwiftUI
private import WidgetKit
private import _AppIntents_SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct Level: View {
    enum Layout {
        case icon, percent, labeled, row

        var showsAmount: Bool { self != .icon }
        var showsName: Bool { self == .labeled || self == .row }
    }

    let device: Snapshot.Device
    let battery: Snapshot.Device.Battery
    let layout: Layout
    let part: (title: LocalizedStringResource, symbol: String)?
    @Environment(\.colorScheme) private var scheme

    private var tint: SwiftUI.Color {
        let role: SolvedColorScheme.Role =
            switch battery.tone {
            case .low: .destructive
            case .warning: .warning
            case .normal: .success
            }
        return SwiftUI.Color(cgColor: SolvedColorScheme.default[scheme == .dark ? .dark : .light][role].cgColor)
    }

    var body: some View {
        let name = part.map { Text($0.title) } ?? Text(device.name)
        let spoken = part.map { Text("\(device.name) \(Text($0.title))", bundle: .module) } ?? name
        let percent = FloatingPointFormatStyle<Double>.Percent.percent.scale(1).precision(.fractionLength(0))
        let amount = Text(battery.level, format: percent).font(.callout.weight(.medium))
        let state: (description: Text, charging: String?, color: SwiftUI.Color) =
            switch (battery.isStale, battery.isCharging) {
            case (true, _): (Text("Last seen at \(battery.level, format: percent)", bundle: .module), nil, .secondary)
            case (false, true): (Text("\(battery.level, format: percent), charging", bundle: .module), "bolt.fill", tint)
            case (false, false), (false, nil): (amount, nil, tint)
            }
        let symbol = Image(systemName: part?.symbol ?? device.symbol).symbolRenderingMode(.hierarchical).accessibilityHidden(true)
        let bolt = state.charging.map { Image(systemName: $0).foregroundStyle(state.color).accessibilityHidden(true) }
        Group {
            switch layout {
            case .row:
                HStack {
                    symbol
                    name.lineLimit(1)
                    Spacer()
                    bolt
                    amount
                    Gauge(value: battery.level, in: BatteryLevel.percentage) { name }.gaugeStyle(.accessoryLinearCapacity).labelsHidden()
                }.frame(maxHeight: .infinity)
            case .icon, .percent, .labeled:
                VStack {
                    Gauge(value: battery.level, in: BatteryLevel.percentage) { symbol }.gaugeStyle(.accessoryCircularCapacity).overlay(alignment: .bottomTrailing) {
                        bolt?.font(.caption2.bold()).background(.background, in: .circle)
                    }
                    layout.showsAmount ? amount : nil
                    layout.showsName ? name.font(.caption).foregroundStyle(.secondary).lineLimit(1) : nil
                }.frame(maxWidth: .infinity)
            }
        }.monospacedDigit().widgetAccentable().tint(state.color).foregroundStyle(battery.isStale ? .secondary : .primary).accessibilityElement(children: .ignore).accessibilityLabel(spoken)
            .accessibilityValue(state.description)
    }
}

struct BatteriesView: View {
    @Environment(\.widgetFamily) private var family
    let devices: [Snapshot.Device]

    var body: some View {
        let layout = family.presentation
        switch layout.columns {
        case let columns?:
            Grid {
                ForEach(devices.prefix(layout.capacity).chunks(ofCount: columns), id: \.first?.id) { row in
                    GridRow { ForEach(row) { device in device.battery.map { Level(device: device, battery: $0, layout: layout.gauge, part: nil) } } }
                }
            }
        case nil:
            let stack = layout.stack
            let levels = devices.lazy.flatMap { device in Battery.parts(in: device.batteries, isStale: \.isStale).lazy.map { (device: device, battery: $0) } }.prefix(layout.capacity)
            stack {
                ForEach(Array(levels).chunked(on: \.device.id), id: \.0) { _, readings in
                    ForEach(Array(readings), id: \.battery.id) { item in Level(device: item.device, battery: item.battery, layout: layout.gauge, part: item.battery.id.label) }
                }
            }
        }
    }
}

struct DeviceView: View {
    @Environment(\.widgetFamily) private var family
    let device: Snapshot.Device

    private var header: some View {
        HStack {
            let symbol = Label(device.status, systemImage: device.symbol).foregroundStyle(device.isConnected ? Color.accentColor : .secondary)
            switch device.connectionTarget {
            case let connect?:
                Button(intent: SetConnectionIntent(device, connect: connect)) { symbol.invalidatableContent() }.accessibilityLabel(
                    connect ? Text("Connect", bundle: .module) : Text("Disconnect", bundle: .module)
                ).accessibilityValue(Text(device.status))
            case nil: symbol
            }
            Text(device.name).font(.headline).lineLimit(1)
            Spacer(minLength: 0)
            device.isAvailable ? nil : Button(intent: ShowPanelIntent()) { Label(LocalizedStringResource("Show Panel", bundle: .module), systemImage: "arrow.up.forward.app") }
        }.buttonStyle(.plain).labelStyle(.iconOnly)
    }

    private func choices(_ control: Snapshot.Device.Control, named: Bool) -> some View {
        VStack(alignment: .leading) {
            named ? Text(control.id.title).font(.caption).foregroundStyle(.secondary) : nil
            HStack {
                ForEach(control.choices) { choice in
                    let selected = choice.id == control.selected
                    let style: (color: Color, traits: AccessibilityTraits) = selected ? (.accentColor, .isSelected) : (.secondary, [])
                    Button(intent: SetDeviceControlIntent(device, choice: choice)) { Text(choice.name).font(.caption).lineLimit(1).frame(maxWidth: .infinity).invalidatableContent() }.buttonStyle(
                        .bordered
                    ).tint(style.color).disabled(selected).accessibilityAddTraits(style.traits).help(choice.name)
                }
            }.controlSize(.small)
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(control.id.title))
    }

    var body: some View {
        let layout = family.presentation
        let levels = layout.compact ? device.compactParts : Battery.parts(in: device.batteries, isStale: \.isStale)
        let controls = device.controls.prefix(layout.controls(levels.count))
        VStack {
            header
            HStack {
                levels.isEmpty ? Text(device.status).font(.subheadline).foregroundStyle(.secondary) : nil
                ForEach(levels) { battery in
                    Level(
                        device: device, battery: battery, layout: layout.named && battery.id.label != nil ? .labeled : .percent,
                        part: layout.compact && battery.id != .chargingCase ? nil : battery.id.label)
                }
            }.frame(maxHeight: .infinity)
            ForEach(controls) { control in choices(control, named: layout.named || controls.count > 1) }
        }
    }
}
