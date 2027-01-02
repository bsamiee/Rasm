internal import CoreFoundation
public import CoreGraphics
internal import CoreHID
internal import Encoding
package import HIDDevices
internal import Host
internal import IOKit
internal import IOKit.hid
internal import IOKit.hidsystem
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct MultitouchDevice: Identifiable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Frame: Equatable, Sendable {
        public let deviceID: MultitouchDevice.ID
        public let contacts: [MultitouchContact]
        public let timestamp: Duration
        public let number: UInt64
    }

    public struct Surface: Hashable, Sendable {
        public let millimeters: SIMD2<Double>

        public init?(millimeters: SIMD2<Double>) {
            switch millimeters {
            case let size where size.x > 0 && size.y > 0 && size.x.isFinite && size.y.isFinite: self.millimeters = size
            default: return nil
            }
        }

        fileprivate init?(_ entry: RegistryEntry) {
            let spans = entry[kIOHIDSurfaceDimensionsKey] as? [String: Any]
            func span(_ key: String, sensor: String) -> Double? {
                let fixed: IOFixed? = RegistryEntry.integer(spans?[key])
                let hundredths: Int32? = RegistryEntry.integer(entry[sensor])
                return fixed.flatMap { word in word > 0 ? Double(word) / Double(1 << 16) : nil } ?? hundredths.map { word in Double(word) / 100 }
            }
            switch (span(kIOHIDWidthKey, sensor: kMTDeviceSensorSurfaceWidthKey), span(kIOHIDHeightKey, sensor: kMTDeviceSensorSurfaceHeightKey)) {
            case (let width?, let height?): self.init(millimeters: SIMD2(width, height))
            default: return nil
            }
        }

        public func millimeters(for normalized: CGVector) -> SIMD2<Double> { millimeters * SIMD2(Double(normalized.dx), Double(normalized.dy)) }
    }

    public let id: UInt64
    public let registryID: UInt64?
    public let senderID: UInt64?
    @Init(default: false) public let isBuiltIn: Bool
    @Init(default: false) public let supportsForce: Bool
    public let preferenceDomain: TrackpadSettings.Domain?
    public let supportsActuation: Bool?
    public let supportsSilentClick: Bool?

    // --- [DISCOVERY]

    public static func attached() throws(TrackpadError) -> [Self] {
        let devices = try TrackpadError.require(MTDevice.copyList() as? [MTDevice], or: .listingFailed)
        let senders = devices.isEmpty ? [] : eventSenders
        return devices.compactMap { Handle($0).descriptor(senders: senders) }
    }

    package static func discovery() async -> HIDDiscovery { await HIDDiscovery(matching: [.init(primaryUsage: .genericDesktop(.mouse)), .init(deviceUsages: [.digitizers(.touchPad)])]) }

    // --- [ACCESS]

    private static var eventSenders: Set<UInt64> {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        defer { extendLifetime(client) }
        let ids = client.services { _ in true }?.compactMap(\.id) ?? []
        return Set(Dictionary(grouping: ids, by: \.self).compactMap { id, matches in matches.count == 1 ? id : nil })
    }

    public var surface: Surface? {
        get throws(TrackpadError) {
            let handle = try Handle(opening: self)
            defer { extendLifetime(handle.device) }
            return handle.entry.flatMap(Surface.init(_:))
        }
    }

    public var usesSystemForceResponse: Bool {
        get throws(TrackpadError) {
            try withExtendedLifetime(Handle(opening: self)) { handle throws(TrackpadError) in
                var isEnabled = false
                let status = unsafe handle.device.getSystemForceResponseEnabled(&isEnabled)
                try TrackpadError.require(status == KERN_SUCCESS, .systemForceResponseFailed(status))
                return isEnabled
            }
        }
    }

    public func setUsesSystemForceResponse(_ isEnabled: Bool) throws(TrackpadError) {
        let status = try withExtendedLifetime(Handle(opening: self)) { handle in handle.device.setSystemForceResponseEnabled(isEnabled) }
        try TrackpadError.require(status == KERN_SUCCESS, .systemForceResponseFailed(status))
        try TrackpadError.require(usesSystemForceResponse == isEnabled, .systemForceResponseUnconfirmed(isEnabled: isEnabled))
    }

    struct Handle: Sendable {
        let device: MTDevice
        let entry: RegistryEntry?
        let registryID: UInt64?

        fileprivate init(_ device: MTDevice) {
            self.device = device
            entry = RegistryEntry(retaining: device.service)
            registryID = entry?.id
        }

        init(opening target: MultitouchDevice) throws(TrackpadError) {
            try TrackpadError.require(target.id != 0, .deviceNotFound(target.id))
            self.init(try TrackpadError.require(MTDevice(deviceID: target.id), or: .deviceNotFound(target.id)))
            try TrackpadError.require(target.registryID == nil || target.registryID == registryID, .deviceNotFound(target.id))
        }

        var eventSender: UInt64? { withExtendedLifetime(device) { entry?.sender(in: MultitouchDevice.eventSenders) } }

        func descriptor(senders: Set<UInt64> = []) -> MultitouchDevice? {
            defer { extendLifetime(device) }
            var id: UInt64 = 0
            var (builtIn, force) = (false, false)
            let identified = unsafe device.getDeviceID(&id) == KERN_SUCCESS && id != 0
            let detected = unsafe device.getBuiltIn(&builtIn) == KERN_SUCCESS && device.getSupportsForce(&force) == KERN_SUCCESS
            func capability(_ key: String) -> Bool? { RegistryEntry.flag(entry?[key]) }
            return identified && detected
                ? MultitouchDevice(
                    id: id, registryID: registryID, senderID: entry?.sender(in: senders), isBuiltIn: builtIn, supportsForce: force,
                    preferenceDomain: (entry?.nearest(stoppingAt: \.isDevice) { entry in entry[kMTDeviceApplePreferenceIdentifierKey] as? String }).flatMap(TrackpadSettings.Domain.init(rawValue:)),
                    supportsActuation: capability(kMTDeviceActuationSupportedKey), supportsSilentClick: capability(kMTDeviceSupportsSilentClickKey)) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RegistryEntry {
    fileprivate var isDevice: Bool { conforms(to: kIOHIDDeviceKey) }

    fileprivate func sender(in senders: Set<UInt64>) -> UInt64? { senders.isEmpty ? nil : nearest(stoppingAt: \.isDevice) { entry in entry.id.flatMap { id in senders.contains(id) ? id : nil } } }
}
