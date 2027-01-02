private import Files
private import Foundation
private import HamvarIntents
private import Host
private import Hosting
private import IdentifiedCollections
private import InputMapping
internal import Interface
private import PrivacyUI
internal import SwiftUI
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct MenuLabel: View {
    @Environment(Session.self) private var session

    var body: some View {
        let selected = session.menuBattery
        let reading = selected.map { Text($0.battery.level, format: .number.precision(.fractionLength(0))) }
        let profile = session.menuProfile
        let summary = profile.map { name in
            let title = Text(verbatim: name)
            return reading.map { Text("\(title) \($0)") } ?? title
        }
        StatusItemGlyph(badge: session.menuStates.first.map { .symbol($0.symbol) }, reading: summary ?? reading, axis: profile == nil ? .vertical : .horizontal) {
            Image(systemName: selected?.device.symbol ?? Snapshot.appSymbol).resizable().scaledToFit().accessibilityHidden(true)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    var menuDescription: StatusItemDescription {
        let battery = menuBattery.map { device, battery in String(localized: "\(battery.title(for: device)) \(battery.percent)") }
        let states = menuStates.map(\.title) + [menuProfile, battery].compactMap(\.self)
        let help: LocalizedStringResource? = states.isEmpty ? nil : "\(states.formatted(.list(type: .and)))"
        return StatusItemDescription(name: "\(AppIdentity.displayName)", value: help, help: help)
    }

    fileprivate var menuProfile: String? { store.imported.flatMap { $0.global.showsProfile ? $0.current?.name : nil } }

    fileprivate var menuStates: [(symbol: String, title: String)] {
        let symbols = Theme.panel.symbols
        return [
            access.permissions.missing.first.map { (symbols.alert.name, String(localized: $0.title ?? "Access required")) },
            indicators.isMuted ? (symbols.mutedMicrophone.name, String(localized: "Microphone muted")) : nil, indicators.layerName.map { (symbols.layers.name, String(localized: "Layer \($0) held")) }
        ].compactMap(\.self)
    }

    fileprivate var menuBattery: (device: Device, battery: Battery)? {
        let selected = store.devices.pinned ?? devices.lastUsed
        return selected.flatMap { devices.all[id: $0] }.flatMap { device in
            let battery: Battery? =
                switch settings.battery {
                case .never: nil
                case .always: device.freshBattery
                case .whenLow: device.currentParts.filter { $0.isLow(for: device.id, in: store.devices) }.min { $0.level < $1.level }
                }
            return battery.map { (device, $0) }
        }
    }
}
