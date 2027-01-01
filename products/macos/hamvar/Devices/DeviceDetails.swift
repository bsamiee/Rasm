private import Algorithms
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Host
internal import IdentifiedCollections
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct DeviceDetails: View {
    let device: Device
    let request: ActionRun

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme

    private var parts: [Battery] {
        let readings = device.batteries
        let (summaries, buds) = readings.lazy.filter { $0.part != .enclosure }.partitioned(by: \.part.isEarbud)
        let main: [Battery] =
            switch summaries.first(where: { !$0.isStale }) {
            case _ where buds.contains(where: { !$0.isStale }): buds
            case let summary?: [summary]
            case nil where buds.isEmpty: Array(summaries.prefix(1))
            case nil: buds
            }
        return main + readings.filter { $0.part == .enclosure }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            if device.kind == .mac {
                facts(session.devices.facts)
            } else {
                ForEach(parts) { battery in BatteryBand(device: device, battery: battery, store: session.store) }
                if let hosts = device.hosts, !hosts.hosts.isEmpty { computer(hosts) }
                if let firmware = device.firmware {
                    LabeledContent {
                        Text(firmware).monospacedDigit().textSelection(.enabled)
                    } label: {
                        Label("Firmware", systemImage: "cpu")
                    }
                }
                if let onboard = device.onboard { memory(onboard) }
                if let listening = device.listening {
                    switch listening.current {
                    case .success(let current)?:
                        switch Result(catching: { () throws(HostError) in try listening.requestableModes }) {
                        case .success(let modes): self.modes(current, available: modes).help(modes.isEmpty ? Text("Listening mode is read-only") : Text("Choose a listening mode"))
                        case .failure(let error): modes(current, available: []).help(error.localizedDescription)
                        }
                    case .failure(let error)?: LabeledContent("Listening", value: "Unavailable").help(error.localizedDescription)
                    case nil: LabeledContent("Listening", value: "Unavailable")
                    }
                }
            }
        }.padding(.bottom, theme.spacing.sm)
    }

    @ViewBuilder private func memory(_ onboard: HIDPP.Onboard) -> some View {
        let hint: Text =
            switch onboard.entries {
            case .failure(let error): Text(error.localizedDescription)
            case .success where onboard.isFactory: Text("Use the factory settings saved on the device")
            case .success: Text("Use settings saved on the device. Application rules and macros require Hamvar.")
            }
        if let mode = onboard.mode {
            let enabled = Binding(
                get: { mode == .onboard }, set: { active in perform { () async throws(DeviceError) in try await session.devices.setOnboard(active ? .onboard : .host, for: device) } })
            let (selected, slots) = onboard.profileChoices
            Group {
                Toggle("Onboard", systemImage: "memorychip", isOn: enabled).help(hint)
                if slots.contains(where: { $0 != selected }) {
                    let selection = Binding(
                        get: { selected },
                        set: { index in perform { () async throws(DeviceError) in try await session.devices.selectProfile(DeviceError.require(index, or: .unsupportedRoute), for: device) } })
                    Picker("Profile", selection: selection) {
                        if selected == nil { Text("Select profile").tag(UInt8?.none).disabled(true) }
                        ForEach(slots, id: \.self) { index in Text(index, format: .number).tag(index).disabled(index == selected) }
                    }.pickerStyle(.menu)
                } else if let selected {
                    LabeledContent("Profile", value: selected, format: .number)
                }
            }.disabled(request.isRunning)
        } else {
            LabeledContent("Onboard", value: "Unavailable").help(hint)
        }
    }

    private func facts(_ facts: Devices.Facts) -> some View {
        Grid(alignment: .leading, horizontalSpacing: theme.spacing.md, verticalSpacing: theme.spacing.md) {
            GridRow {
                fact("Model", facts.model)
                fact("Chip", facts.chip)
                fact("Memory", Int64(clamping: facts.memory).formatted(.byteCount(style: .memory)))
            }
            GridRow {
                fact("macOS", facts.system)
                fact("Startup disk", facts.startupDisk)
                fact("Serial number", facts.serialNumber)
            }
        }.textSelection(.enabled)
    }

    private func fact(_ name: LocalizedStringResource, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            Text(name).foregroundStyle(.secondary).textRole(.caption)
            Text(value ?? "—").textRole(.callout).lineLimit(1).helpWhenTruncated(Text(value ?? "—"))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func computer(_ hosts: HIDPP.Hosts) -> some View {
        let slots = hosts.hosts.map { Identified($0, id: \.index) }
        let selection = Binding(
            get: { hosts.current },
            set: { index in
                perform { () async throws(DeviceError) in
                    let target = try DeviceError.require(slots.first { $0.id == index }?.value, or: .staleTarget)
                    try await session.devices.selectHost(target, for: device.id)
                }
            })
        return LabeledContent {
            TabRow("Computer", slots, selection: selection) { slot in
                let number = Int(slot.id) + 1
                let (disabled, hint): (Bool, String) =
                    switch slot.value.details {
                    case _ where slot.id == hosts.current: (false, String(localized: "This Mac"))
                    case _ where slot.id >= hosts.count: (true, String(localized: "Unavailable"))
                    case .success(let details) where details.paired == false: (true, String(localized: "Not paired"))
                    case .failure(.missingFeature): (false, String(localized: "Pairing status unavailable"))
                    case .failure(let error): (true, error.localizedDescription)
                    case .success:
                        switch slot.value.name {
                        case .success(let name)? where !name.isEmpty: (false, name)
                        case .failure(let error)?: (false, error.localizedDescription)
                        default: (false, String(localized: "Computer \(number)"))
                        }
                    }
                return PickerOption(number.formatted(), isDisabled: disabled) { label in label.help(hint).accessibilityHint(hint) }
            }.buttonSizing(.fitted).disabled(request.isRunning || device.hidpp == nil)
        } label: {
            Label("Computer", systemImage: "laptopcomputer")
        }
    }

    private func modes(_ current: AudioDevice.ListeningMode, available: Set<AudioDevice.ListeningMode>) -> some View {
        let selection = Binding(get: { current }, set: { mode in perform { () async throws(HostError) in try await session.devices.setListeningMode(mode, for: device.id) } })
        let order: [AudioDevice.ListeningMode] = [.off, .transparency, .adaptive, .noiseCancellation]
        let choices = order.filter { $0 == current || available.contains($0) }.map { Identified($0, id: \.self) }
        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Label("Listening", systemImage: "ear")
            TabRow("Listening", choices, selection: selection) { mode in
                let title: LocalizedStringResource =
                    switch mode.id {
                    case .off: "Off"
                    case .transparency: "Transparency"
                    case .adaptive: "Adaptive"
                    case .noiseCancellation: "Noise Cancellation"
                    }
                return PickerOption(String(localized: title))
            }.buttonSizing(.fitted).disabled(request.isRunning || device.endpoint == nil || available.isEmpty)
        }
    }

    private func perform<Failure: Error>(_ command: @escaping @MainActor () async throws(Failure) -> Void) {
        request.start { _ async throws(Failure) in
            try await command()
        } onCompletion: { result in
            switch result {
            case .failure(let error)?: session.report(error)
            case .success?, nil: break
            }
        }
    }
}
