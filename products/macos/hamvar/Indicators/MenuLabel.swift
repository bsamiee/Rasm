private import AppKit
private import Foundation
private import IdentifiedCollections
internal import Interface
internal import SwiftUI
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct MenuLabel: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.statusItem) private var metrics

    var body: some View {
        let label = session.indicators.label
        let reading = label.level.map { Text($0, format: .number.precision(.fractionLength(0))) }
        StatusItemGlyph(reading: reading) {
            Image(systemName: label.symbol).resizable().scaledToFit().accessibilityHidden(true).overlay(alignment: .bottomTrailing) {
                label.badge.map { badge in
                    Image(systemName: badge).font(.system(size: metrics.lineFontSize, weight: .medium)).padding(metrics.haloWidth).background { Circle().blendMode(.destinationOut) }
                        .accessibilityHidden(true)
                }
            }
        }.frame(width: metrics.size.width, height: metrics.size.height + 2 * metrics.artworkInset)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Indicators {
    var description: StatusItemDescription {
        let name = NSRunningApplication.current.localizedName ?? ProcessInfo.processInfo.processName
        let help = label.help
        return StatusItemDescription(name: "\(name)", value: help, help: help)
    }

    fileprivate var label: (symbol: String, level: Double?, badge: String?, help: LocalizedStringResource?) {
        let selected = session.flatMap { session -> (Device, Battery)? in
            let preferences = session.store.preferences
            let id =
                switch preferences.devices.menu {
                case .off: Device.ID?.none
                case .lastUsed: session.devices.lastUsed
                case .device(let id): Optional(id)
                }
            return id.flatMap { session.devices.all[id: $0] }.flatMap { device in
                let battery: Battery? =
                    switch preferences.menuBattery {
                    case .never: nil
                    case .always: device.freshBattery
                    case .whenLow: device.currentParts.lazy.filter { $0.isLow(for: device.id, in: preferences.devices) }.min { candidate, minimum in candidate.level < minimum.level }
                    }
                return battery.map { (device, $0) }
            }
        }
        let issue = session?.access.issue
        let badge: String? =
            switch (issue, isMuted, layerName) {
            case (.some, _, _): "exclamationmark.triangle.fill"
            case (_, true, _): "microphone.slash.fill"
            case (_, _, .some): "square.stack.3d.up"
            default: nil
            }
        let descriptions = [
            issue.map { String(localized: $0) }, isMuted ? String(localized: "Microphone muted") : nil, layerName.map { String(localized: "Layer \($0) held") },
            selected.map { device, battery in String(localized: "\(battery.title(for: device)) \(battery.percent)") }
        ].compactMap(\.self)
        let help: LocalizedStringResource? = descriptions.isEmpty ? nil : "\(descriptions.formatted(.list(type: .and)))"
        return (selected?.0.symbol ?? "computermouse", selected?.1.level, badge, help)
    }
}
