private import Encoding
internal import Foundation
internal import HIDDevices
internal import HamvarIntents
internal import Host
private import Hosting
private import IdentifiedCollections

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct DeviceControl: Identifiable, Sendable {
    struct Choice: Identifiable, Sendable {
        let id: Snapshot.Device.Control.Selection
        let name: String
        var label: String?
        var hint: String?
        var isAvailable = true
    }

    let id: Snapshot.Device.Control.Kind
    var selected: Snapshot.Device.Control.Selection?
    var choices: [Choice] = []
    var hint: String?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension DeviceControl {
    fileprivate init(_ listening: AudioDevice.Listening) {
        let modes = Result { () throws(HostError) in try listening.requestableModes }
        let available = modes.success ?? []
        let current = listening.current?.success
        let access = available.isEmpty ? String(localized: "Listening mode is read-only") : String(localized: "Choose a listening mode")
        self.init(
            id: .listening, selected: current.map { .listening($0) },
            choices: AudioDevice.ListeningMode.allCases.filter { mode in current != nil && (mode == current || available.contains(mode)) }.map { mode in
                Choice(id: .listening(mode), name: String(localized: mode.title), isAvailable: available.contains(mode))
            }, hint: (listening.current?.failure ?? modes.failure)?.localizedDescription ?? access)
    }

    fileprivate init(_ hosts: HIDPP.Hosts) {
        let choices = hosts.hosts.map { host in
            let number = Int(host.index) + 1
            let standard = String(localized: "Computer \(number)")
            let name = host.name?.success.flatMap { $0.isEmpty ? nil : $0 } ?? standard
            let (title, hint, isAvailable): (String, String, Bool) =
                switch host.availability {
                case .current: (String(localized: "This Mac"), String(localized: "This Mac"), true)
                case .paired: (name, host.name?.failure?.localizedDescription ?? name, true)
                case .unknown: (name, String(localized: "Pairing status unavailable"), true)
                case .empty: (standard, String(localized: "Not paired"), false)
                case .unavailable(let error): (standard, error.localizedDescription, false)
                }
            return Choice(id: .computer(host.index), name: title, label: number.formatted(), hint: hint, isAvailable: isAvailable)
        }
        self.init(id: .computer, selected: .computer(hosts.current), choices: choices)
    }

    fileprivate static func memory(_ onboard: HIDPP.Onboard) -> [Self] {
        let hint =
            switch onboard.entries {
            case .failure(let error): error.localizedDescription
            case .success where onboard.isFactory: String(localized: "Use the factory settings saved on the device")
            case .success: String(localized: "Use settings saved on the device. Application rules and macros require \(AppIdentity.displayName).")
            }
        let modes = onboard.mode.map { _ in HIDPP.Onboard.Mode.allCases.map { Choice(id: .memory($0), name: String(localized: $0.title)) } }
        let (selected, slots) = onboard.profileChoices
        return [
            Self(id: .memory, selected: onboard.mode.map { .memory($0) }, choices: modes ?? [], hint: hint),
            Self(id: .profile, selected: selected.map { .profile($0) }, choices: slots.map { Choice(id: .profile($0), name: $0.formatted(), isAvailable: $0 != selected) })
        ]
    }
}

nonisolated extension HIDPP.Onboard.Mode {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .host: "Computer"
        case .onboard: "Onboard"
        }
    }
}

nonisolated extension Device {
    var controls: [DeviceControl] {
        let settings = [entry.listening.map(DeviceControl.init), hosts.map(DeviceControl.init)].compactMap(\.self) + (onboard.map(DeviceControl.memory) ?? [])
        return settings.filter { control in !control.choices.isEmpty || control.hint != nil }
    }
}

extension Devices {
    func select(_ selection: Snapshot.Device.Control.Selection?, for id: Device.ID) async throws(any Error) {
        let selection = try CommandError.require(selection, or: .control)
        let device = try CommandError.require(all[id: id], or: .control)
        try CommandError.require(device.controls.contains { control in control.choices.contains { $0.id == selection && $0.isAvailable } }, .control)
        switch selection {
        case .listening(let mode): try await setListeningMode(mode, for: id)
        case .computer(let index): try await selectHost(CommandError.require(device.hosts?.hosts.first { $0.index == index }, or: .control), for: id)
        case .memory(let mode): try await setOnboard(.mode(mode), for: device)
        case .profile(let slot): try await setOnboard(.profile(slot), for: device)
        }
    }
}
