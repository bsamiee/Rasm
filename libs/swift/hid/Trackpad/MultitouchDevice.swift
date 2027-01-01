internal import CoreFoundation
public import CoreGraphics
internal import CoreHID
internal import Encoding
package import HIDDevices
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
        public let widthMillimeters: Double?
        public let heightMillimeters: Double?

        public init(widthMillimeters: Double? = nil, heightMillimeters: Double? = nil) {
            func span(_ value: Double) -> Double? { value.isFinite && value > 0 ? value : nil }
            self.widthMillimeters = widthMillimeters.flatMap(span)
            self.heightMillimeters = heightMillimeters.flatMap(span)
        }

        fileprivate init(_ entry: RegistryEntry?) {
            let spans = entry?.property(kIOHIDSurfaceDimensionsKey) as? [String: Any]
            func millimeters(_ key: String) -> Double? {
                let fixed: IOFixed? = RegistryEntry.integer(spans?[key])
                return switch fixed {
                case let word? where word > 0: Double(word) / (Double(UInt16.max) + 1)
                default: RegistryEntry.integer(entry?.property("Sensor Surface \(key)")).map { (word: Int32) in Double(word) / 100 }
                }
            }
            self.init(widthMillimeters: millimeters(kIOHIDWidthKey), heightMillimeters: millimeters(kIOHIDHeightKey))
        }

        public func millimeters(for normalized: CGVector) -> (dx: Double?, dy: Double?) {
            func measured(_ value: Double) -> Double? { value.isFinite ? value : nil }
            return (widthMillimeters.flatMap { measured($0 * normalized.dx) }, heightMillimeters.flatMap { measured($0 * normalized.dy) })
        }

        public func millimeters(from start: CGPoint, to end: CGPoint) -> (dx: Double?, dy: Double?) { millimeters(for: CGVector(dx: end.x - start.x, dy: end.y - start.y)) }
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
        try TrackpadError.require(MTDevice.canList(), .unavailable)
        let devices = try TrackpadError.require(MTDevice.copyList() as? [MTDevice], or: .listingFailed)
        let senders = devices.isEmpty ? [] : eventSenders
        return devices.compactMap { Handle($0).descriptor(senders: senders) }
    }

    public static func changes() async -> some AsyncSequence<Void, any Error> & Sendable { await discovery().map { _ in () } }
    package static func discovery() async -> HIDDiscovery { await HIDDiscovery(matching: [.init(primaryUsage: .genericDesktop(.mouse)), .init(deviceUsages: [.digitizers(.touchPad)])]) }

    // --- [ACCESS]

    private static var eventSenders: Set<UInt64> {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        defer { extendLifetime(client) }
        let ids = client.services { _ in true }?.compactMap(\.id) ?? []
        return Set(Dictionary(grouping: ids, by: \.self).compactMap { id, matches in matches.count == 1 ? id : nil })
    }

    public func surfaceDimensions() throws(TrackpadError) -> Surface { try withExtendedLifetime(Handle(opening: self)) { Surface($0.entry) } }

    struct Handle: Sendable {
        let device: MTDevice
        let entry: RegistryEntry?
        let registryID: UInt64?

        fileprivate init(_ device: MTDevice) {
            self.device = device
            let service = MTDevice.canReadService() ? device.service : IO_OBJECT_NULL
            entry = service == IO_OBJECT_NULL ? nil : RegistryEntry(service)
            registryID = entry?.id
        }

        init(opening target: MultitouchDevice) throws(TrackpadError) {
            try TrackpadError.require(target.id != 0, .deviceNotFound(target.id))
            try TrackpadError.require(MTDevice.canOpen() && (target.registryID == nil || MTDevice.canReadService()), .unavailable)
            self.init(try TrackpadError.require(MTDevice(deviceID: target.id), or: .deviceNotFound(target.id)))
            try TrackpadError.require(target.registryID == nil || target.registryID == registryID, .deviceNotFound(target.id))
        }

        var eventSender: UInt64? { withExtendedLifetime(device) { entry?.sender(in: MultitouchDevice.eventSenders, id: registryID) } }

        func descriptor(senders: Set<UInt64> = []) -> MultitouchDevice? {
            defer { extendLifetime(device) }
            var id: UInt64 = 0
            let identified = unsafe MTDevice.canReadIdentity() && device.getDeviceID(&id) == KERN_SUCCESS && id != 0
            func capability(_ key: String) -> Bool? { entry?.property(key).flatMap { decodedProperty($0, as: Bool.self) } }
            return identified
                ? MultitouchDevice(
                    id: id, registryID: registryID, senderID: entry?.sender(in: senders, id: registryID), isBuiltIn: device.isBuiltIn, supportsForce: device.supportsForce,
                    preferenceDomain: (entry?.nearest { $0.property("ApplePreferenceIdentifier") } as? String).flatMap(TrackpadSettings.Domain.init(rawValue:)),
                    supportsActuation: capability("ActuationSupported"), supportsSilentClick: capability("SupportsSilentClick")) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RegistryEntry {
    fileprivate func nearest<Value>(_ read: (Self) -> Value?) -> Value? { read(self) ?? (conforms(to: kIOHIDDeviceKey) ? nil : firstParent { $0.nearest(read) }) }

    fileprivate func sender(in senders: Set<UInt64>, id: UInt64?) -> UInt64? {
        senders.isEmpty
            ? nil
            : nearest { entry in
                let candidate = entry.object == object ? id : entry.id
                return candidate.flatMap { senders.contains($0) ? $0 : nil }
            }
    }
}
