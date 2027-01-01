internal import Encoding
internal import Foundation
internal import Host
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable struct AudioSettings: PreferenceRecord {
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
        route("Output", for: .output, current: session.devices.output, selection: $settings.output)
        route("Input", for: .input, current: session.devices.input, selection: $settings.input)
    }

    private func route(_ title: LocalizedStringResource, for route: AudioDevice.Route, current: AudioDevice?, selection: Binding<AudioSettings.Route>) -> some View {
        let devices = session.devices.audio
        let options = devices.map { ($0, $0.canBeDefault(for: route)) }
        let available = options.compactMap { device, status in status == .success(true) ? device : nil }
        let failures: [String] = options.compactMap { device, status in
            if case .failure(let error) = status { String(localized: "\(device.name) could not be read. \(error.localizedDescription)") } else { nil }
        }
        return PanelSection(title) {
            LabeledContent("In use") { if let current { Text(current.name).lineLimit(1).help(current.uid) } else { Text("Unavailable").foregroundStyle(.secondary) } }.panelRow(.detail)
            picker("Preferred", choices: available, selection: selection.preferred).help("Choose System to let macOS select the device")
            if let saved = selection.wrappedValue.preferred {
                picker("Fallback", choices: available.filter { $0.uid != saved }, selection: selection.fallback).help("Used when the preferred device leaves")
            }
            if !failures.isEmpty {
                let details = failures.joined(separator: "\n")
                DisclosureGroup {
                    Text(details).textSelection(.enabled)
                } label: {
                    Label("Some devices could not be read", systemImage: "exclamationmark.triangle")
                }.disclosureGroupStyle(.header(edge: .leading, heading: .caption)).textRole(.caption).help(details).panelRow(.detail)
            }
        }
    }

    private func picker(_ title: LocalizedStringResource, choices: [AudioDevice], selection: Binding<String?>) -> some View {
        Picker(selection: selection) {
            Text("System").tag(String?.none)
            if let saved = selection.wrappedValue, !choices.contains(where: { $0.uid == saved }) {
                let name = session.devices.audio.first { $0.uid == saved }?.name ?? saved
                Text("\(name) (unavailable)").lineLimit(1).tag(saved).disabled(true).help(saved)
            }
            ForEach(choices) { device in Text(device.name).help(device.uid).accessibilityHint(device.uid) }
        } label: {
            Text(title)
        }.pickerStyle(.menu).disabled(choices.isEmpty && selection.wrappedValue == nil).panelRow()
    }
}
