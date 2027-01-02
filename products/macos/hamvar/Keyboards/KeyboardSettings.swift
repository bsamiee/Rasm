internal import CasePaths
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Host
internal import InputMapping
internal import Keyboard
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable struct KeyboardSettings: PreferenceRecord {
    var remap = false
    var layout = KeyboardReport.StandardType.ansi
    var beforeLogin = false
    var keysWithoutDevice = false
    private var options: [Device.ID: JSONDocument<KeyboardRemapper.Device.Options>] = [:]
    var cancelWindow = KeyboardRemapper.Options().cancelWindow

    subscript(device: Device, under profile: MappingDocument.Profile.Options?) -> KeyboardRemapper.Device.Options {
        get { options[device.id]?.known ?? imported(device, from: profile) }
        set { options[device.id] = newValue == imported(device, from: profile) ? nil : JSONDocument(newValue, keeping: options[device.id]) }
    }

    private func imported(_ device: Device, from profile: MappingDocument.Profile.Options?) -> KeyboardRemapper.Device.Options {
        profile?.settings(for: device.identities, isBuiltInKeyboard: device.isBuiltIn && device.kind == .keyboard) ?? .init()
    }

    func includes(_ device: Device, under profile: MappingDocument.Profile.Options?) -> Bool { KeyboardRemapper.Policy(ignoresPointers: profile?.ignoresPointers ?? true).includes(device.identities) }

    func routes(_ device: Device, under profile: MappingDocument.Profile.Options?) -> Bool { self[device, under: profile].enabled ?? includes(device, under: profile) }

    mutating func replace(_ prior: Device.ID, with id: Device.ID) {
        let moved = options.removeValue(forKey: prior)
        options[id] = options[id] ?? moved
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Device { var identities: Set<HIDConnection.Descriptor.Identity> { Set(entry.interfaces.values.filter { $0.position == nil }.map(\.descriptor.identity)) } }

nonisolated extension ActionValue {
    struct Mapping: Sendable {
        var output = KeyboardRemapper.Output.deferred
        var trigger: Trigger?
        var modifiers = CGEventFlags()
        var delta = SIMD2<Double>.zero
    }

    var projection: ActionProjection { self[case: \.variable].map(ActionProjection.assignment) ?? descriptor.mapping.output.projection }
}
