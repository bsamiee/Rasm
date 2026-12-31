public import AppKit
internal import CoreHID
internal import Encoding
package import HIDDevices
internal import IOKit
internal import IOKit.hid
internal import MacOSSPI
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MultitouchDevice: Identifiable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Frame: Equatable, Sendable {
        public let deviceID: MultitouchDevice.ID
        public let contacts: [MultitouchContact]
        public let timestamp: Duration
        public let number: UInt64
    }

    public struct Haptic: Hashable, Codable, Sendable {
        public enum Outcome: Equatable, Sendable {
            case actuated
            case fallbackScheduled(after: TrackpadError)
        }

        public static let generic = Self(fallback: .generic)
        public static let alignment = Self()
        public static let levelChange = Self(actuationID: 6, fallback: .levelChange)

        public var actuationID: Int32
        public var flags: UInt32
        public var intensity: Float
        public var duration: Float
        private var pattern: Int?

        public init(actuationID: Int32 = 1, flags: UInt32 = 0, intensity: Float = 1, duration: Float = 0.01, fallback: NSHapticFeedbackManager.FeedbackPattern? = .alignment) {
            (self.actuationID, self.flags, self.intensity, self.duration, pattern) = (actuationID, flags, intensity, duration, fallback?.rawValue)
        }

        public var fallback: NSHapticFeedbackManager.FeedbackPattern? {
            get { pattern.flatMap(NSHapticFeedbackManager.FeedbackPattern.init(rawValue:)) }
            set { pattern = newValue?.rawValue }
        }

        static func play(open: () -> Int32, actuate: () -> Int32, close: () -> Int32) throws(TrackpadError) {
            let opened = open()
            try TrackpadError.require(opened == KERN_SUCCESS, .actuatorOpenFailed(opened))
            let (performed, closed) = (actuate(), close())
            try TrackpadError([performed == KERN_SUCCESS ? nil : .actuationFailed(performed), closed == KERN_SUCCESS ? nil : .actuatorCloseFailed(closed)])?.raise()
        }
    }

    public let id: UInt64
    @Init(default: nil) public let registryID: UInt64?
    @Init(default: nil) public let senderID: UInt64?
    @Init(default: false) public let isBuiltIn: Bool
    @Init(default: false) public let supportsForce: Bool

    private init?(_ device: MTDevice) {
        var id: UInt64 = 0
        switch unsafe (device.getDeviceID(&id), id) {
        case (KERN_SUCCESS, 1...):
            let (registryID, senderID) = device.identifiers
            self.init(id: id, registryID: registryID, senderID: senderID, isBuiltIn: device.isBuiltIn, supportsForce: device.supportsForce)
        default: return nil
        }
    }

    // --- [DISCOVERY]

    public static func attached() throws(TrackpadError) -> [Self] {
        try TrackpadError.require(MTDevice.canList(), .unavailable)
        return try TrackpadError.require(MTDevice.copyList() as? [MTDevice], or: .listingFailed).compactMap(Self.init)
    }

    public static func changes() async -> some AsyncSequence<Void, any Error> & Sendable { await discovery().map { _ in () } }
    package static func discovery() async -> HIDDiscovery { await HIDDiscovery(matching: [.init(primaryUsage: .genericDesktop(.mouse)), .init(deviceUsages: [.digitizers(.touchPad)])]) }

    // --- [ACCESS]

    public func surfaceDimensions() throws(TrackpadError) -> (widthMillimeters: Double?, heightMillimeters: Double?) {
        let spans = try opened().device.surfaceDimensions
        func millimeters(_ key: String) -> Double? { RegistryEntry.integer(spans?[key]).flatMap { (word: Int32) in word > 0 ? Double(word) / 65_536 : nil } }
        return (millimeters(kIOHIDWidthKey), millimeters(kIOHIDHeightKey))
    }

    func opened() throws(TrackpadError) -> (device: MTDevice, senderID: UInt64?) {
        try TrackpadError.require(id != 0, .deviceNotFound(id))
        try TrackpadError.require(MTDevice.canOpen() && (registryID == nil || MTDevice.canReadService()), .unavailable)
        let device = try TrackpadError.require(MTDevice(deviceID: id), or: .deviceNotFound(id))
        let identifiers = device.identifiers
        try TrackpadError.require(registryID == nil || registryID == identifiers.registryID, .deviceNotFound(id))
        return (device, identifiers.senderID)
    }

    // --- [HAPTICS]

    @discardableResult public func actuate(_ haptic: Haptic = .alignment, allowingFallback: @escaping @Sendable () -> Bool = { true }) throws(TrackpadError) -> Haptic.Outcome {
        do throws(TrackpadError) {
            try TrackpadError.require(id != 0, .deviceNotFound(id))
            try TrackpadError.require(MTActuator.isAvailable(), .unavailable)
            let verified = try registryID == nil ? nil : opened().device
            defer { extendLifetime(verified) }
            let actuator = try TrackpadError.require(MTActuator(deviceID: id), or: .deviceNotFound(id))
            try Haptic.play(
                open: { actuator.open() }, actuate: { actuator.actuate(haptic.actuationID, flags: haptic.flags, intensity: haptic.intensity, duration: haptic.duration) }, close: { actuator.close() })
            return .actuated
        } catch {
            switch (error, haptic.fallback) {
            case (.actuatorCloseFailed, _), (_, nil): throw error
            case (_, let pattern?):
                Task { @MainActor in (allowingFallback() ? NSHapticFeedbackManager.defaultPerformer : nil)?.perform(pattern, performanceTime: .now) }
                return .fallbackScheduled(after: error)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTDevice {
    fileprivate var identifiers: (registryID: UInt64?, senderID: UInt64?) {
        withExtendedLifetime(self) { device in
            let entry = device.registryEntry
            return (entry?.id, entry?.senderID)
        }
    }

    fileprivate var surfaceDimensions: [String: Any]? { withExtendedLifetime(self) { device in device.registryEntry?.property(kIOHIDSurfaceDimensionsKey) as? [String: Any] } }

    private var registryEntry: RegistryEntry? {
        let object = MTDevice.canReadService() ? service : IO_OBJECT_NULL
        return object == IO_OBJECT_NULL ? nil : RegistryEntry(object)
    }
}

extension RegistryEntry { fileprivate var senderID: UInt64? { (conforms(to: "IOHIDEventService") ? id : nil) ?? firstParent(\.senderID) } }
