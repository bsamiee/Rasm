internal import Encoding
internal import Foundation
internal import Host
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct AudioSettings: Equatable, Sendable {
    struct Route: Codable, Equatable, Sendable {
        var preferred: String? { didSet { fallback = preferred == nil || preferred == fallback ? nil : fallback } }
        var fallback: String?
    }

    @JSONDocument var output = Route()
    @JSONDocument var input = Route()
}

struct AudioRoutes: View {
    @Environment(Session.self) private var session
    @Binding var settings: AudioSettings

    var body: some View {
        AudioRoute(title: "Output", route: .output, devices: session.devices.audio, current: session.devices.output, selection: $settings.output)
        AudioRoute(title: "Input", route: .input, devices: session.devices.audio, current: session.devices.input, selection: $settings.input)
    }
}

private struct AudioRoute: View {
    let title: LocalizedStringResource
    let route: AudioDevice.Route
    let devices: [AudioDevice]
    let current: AudioDevice?
    @Binding var selection: AudioSettings.Route

    @Environment(\.theme.menu.row) private var row

    var body: some View {
        let options = devices.map { ($0, $0.canBeDefault(for: route)) }
        let available = options.filter { $0.1 == .success(true) }.map(\.0)
        let failures = options.compactMap { device, status in status.failure.map { String(localized: "\(device.name) could not be read. \($0.localizedDescription)") } }
        PanelSection(title, rows: row) {
            LabeledContent {
                current.map { Text(verbatim: $0.name) } ?? Text("Unavailable").foregroundStyle(.secondary)
            } label: {
                Text("In use")
            }.lineLimit(1).rowMetrics(.detail)
            picker("Preferred", choices: available, selection: $selection.preferred).help("Choose System to let macOS select the device")
            selection.preferred.map { preferred in picker("Fallback", choices: available.filter { $0.id != preferred }, selection: $selection.fallback).help("Used when the preferred device leaves") }
            failures.isEmpty
                ? nil
                : DisclosureGroup {
                    ForEach(failures, id: \.self) { failure in Text(verbatim: failure).textSelection(.enabled) }
                } label: {
                    Label("Some devices could not be read", systemImage: Theme.panel.symbols.warning.name)
                }.disclosureGroupStyle(.header(edge: .leading, heading: .caption)).textRole(.caption).rowMetrics(.detail)
        }
    }

    private func picker(_ title: LocalizedStringResource, choices: [AudioDevice], selection: Binding<String?>) -> some View {
        let prompt: LocalizedStringResource = selection.wrappedValue.map { saved in devices.first { $0.id == saved }.map { "\($0.name) (unavailable)" } ?? "Unavailable device" } ?? "System"
        return SearchPicker(title, choices, selection: .init(selection), prompt: prompt) { PickerOption($0.name) }.disabled(choices.isEmpty && selection.wrappedValue == nil)
    }
}
