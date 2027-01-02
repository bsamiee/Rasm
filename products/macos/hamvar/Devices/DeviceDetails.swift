internal import Foundation
internal import HamvarIntents
internal import Host
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct DeviceDetails: View {
    let device: Device
    let request: ActionRun

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        VStack(alignment: .leading, spacing: spacing.sm) {
            switch device.kind {
            case .mac: HardwareFacts(facts: session.devices.facts)
            default: accessory
            }
        }.padding(.bottom, spacing.sm)
    }

    @ViewBuilder private var accessory: some View {
        ForEach(Battery.parts(in: device.batteries, isStale: \.isStale)) { battery in BatteryMeter(device: device, battery: battery, store: session.store) }
        device.firmwareVersion.map { firmware in
            LabeledContent {
                Text(verbatim: firmware).monospacedDigit().textSelection(.enabled)
            } label: {
                Label("Firmware", systemImage: "cpu")
            }
        }
        ForEach(device.controls) { control in DeviceControlRow(control: control, select: select) }.disabled(request.isRunning)
    }

    private func select(_ selection: Snapshot.Device.Control.Selection?) { request.start(action: { _ in try await session.devices.select(selection, for: device.id) }, onFailure: session.report) }
}

private struct DeviceControlRow: View {
    let control: DeviceControl
    let select: (Snapshot.Device.Control.Selection?) -> Void

    var body: some View {
        Group {
            switch control.id {
            case _ where control.choices.isEmpty:
                LabeledContent {
                    Text("Unavailable")
                } label: {
                    Text(control.id.title)
                }
            case .listening: options(systemImage: "ear")
            case .computer: options(systemImage: "laptopcomputer")
            case .memory: Toggle(control.id.title, systemImage: "memorychip", isOn: Binding(get: { control.selected == .memory(.onboard) }, set: { select(.memory($0 ? .onboard : .host)) }))
            case .profile:
                let selection = control.selected.map { selected in OptionSelection(Binding(get: { selected }, set: { select($0) })) }
                SearchPicker(control.id.title, control.choices, selection: selection ?? .init(onSelect: { select($0) }), prompt: "Select profile") { choice in
                    PickerOption(choice.name, isDisabled: !choice.isAvailable)
                }
            }
        }.help(control.hint ?? "")
    }

    private func options(systemImage: String) -> some View {
        LabeledContent {
            control.selected.map { selected in
                TabRow(control.id.title, control.choices, selection: .init(Binding(get: { selected }, set: { select($0) }))) { choice in
                    PickerOption(choice.label ?? choice.name, isDisabled: !choice.isAvailable && choice.id != selected) { label in
                        label.help(choice.hint ?? choice.name).accessibilityHint(choice.hint ?? choice.name)
                    }
                }.buttonSizing(.fitted)
            }
        } label: {
            Label(control.id.title, systemImage: systemImage)
        }
    }
}

private struct HardwareFacts: View {
    let facts: ProcessInfo.Hardware

    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: spacing.md, verticalSpacing: spacing.md) {
            GridRow {
                fact("Model", facts.model)
                fact("Chip", facts.chip)
                fact("Memory", facts.memory.map { Int64(clamping: $0).formatted(.byteCount(style: .memory)) })
            }
            GridRow {
                fact("macOS", facts.system)
                fact("Startup disk", facts.startupDisk)
                fact("Serial number", facts.serialNumber)
            }
        }.textSelection(.enabled)
    }

    private func fact(_ name: LocalizedStringResource, _ value: String?) -> some View {
        let value = value.map { Text(verbatim: $0) } ?? Text("—")
        return VStack(alignment: .leading, spacing: spacing.xxs) {
            Text(name).foregroundStyle(.secondary).textRole(.caption)
            value.textRole(.callout).lineLimit(1).helpWhenTruncated(value)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
