private import AsyncAlgorithms
public import CasePaths
private import Concurrency
internal import CoreHID
private import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum HIDPP: Sendable {
    case direct(Device)
    case receiver(Receiver)

    @CasePathable @dynamicMemberLookup public enum Field: HIDConnection.Setting {
        case wheelDiversion
        case highResolution
        case wheelInversion
        case thumbwheelDiversion
        case thumbwheelInversion
        case control(Control.ID, Reporting.Setting)
        case remap(Control.ID)
        case receiverNotification(UInt8)
        case configurationCookie
        case hapticEnabled
        case hapticPowerSave
        case hapticIntensity
        case forceThreshold(UInt8)
        case reportInterval
        case sensitivity(UInt8)
        case mode
        case threshold
        case storedThreshold
        case torque
        case name
        case hostName(UInt8)
        case host
        case profile
        case profileData
        case dpiIndex
    }

    public struct Centurion: Sendable {
        public enum Route: Sendable {
            case direct
            case addressed(UInt8)
        }

        public let report: HIDReport
        private let offset: Int

        public init(_ report: HIDReport, route: Route) throws(DeviceError) {
            let offset =
                switch (route, report.id?.rawValue) {
                case (.direct, 0x51): 1
                case (.addressed(let address), 0x50) where report.wireBytes.dropFirst().first == address: 2
                default: throw .unsupportedRoute
                }
            let isComplete = report.wireBytes.count == 64 && (3..<(report.wireBytes.count - offset)).contains(Int(report[offset]))
            try DeviceError.require(isComplete, .malformed(report.wireBytes, offset: offset))
            (self.report, self.offset) = (report, offset)
        }

        public var address: UInt8? { offset == 2 ? report[1] : nil }
        public var flags: UInt8 { report[offset + 1] }
        public var feature: UInt8 { report[offset + 2] }
        public var function: UInt8 { report[offset + 3] }
        public var payload: Data { report.bytes((offset + 2)..<(offset + 1 + Int(report[offset]))) }
    }

    public struct Device: HIDConnection.Peripheral {
        public let target: HIDConnection.Target
        public let version: Version
        public let wirelessStatus: Result<Feature?, DeviceError>
        public let pairingUnit: Result<Identity.Unit?, DeviceError>?
        let connection: HIDConnection
    }

    public struct Event: Sendable {
        @CasePathable @dynamicMemberLookup public enum Kind: Sendable {
            case link(position: UInt8, state: Slot.Link, productID: UInt16?)
            case wireless(status: UInt8, request: UInt8, reason: UInt8)
            case battery(Battery.Status)
            case hapticStatus(HIDPP.Haptics.Status)
            case hostRequest(from: UInt8, to: UInt8)
            case wheel(Wheel.Movement)
            case wheelSwitch(UInt8)
            case thumbwheel(Thumbwheel.Movement)
            case pressed([Control.ID])
            case xy(x: Int16, y: Int16)
            case analytics([Control.Analytics])
            case rawWheel(Wheel.Movement)
        }

        public let target: HIDConnection.Target
        public let address: UInt8
        public let kind: Kind
    }

    // --- [READINGS]

    public struct Reading: Sendable {
        public let feature: Feature
        public let report: HIDReport
        public let receivedAt: ContinuousClock.Instant

        public var target: HIDConnection.Target { feature.target }
        public var width: Int { report.wireBytes.count }
        public var parameters: Data { report.bytes(Frame.headerLength..<width) }

        subscript(offset: Int) -> UInt8 { report[Frame.headerLength + offset] }
        subscript(ifPresent offset: Int) -> UInt8? { report[ifPresent: Frame.headerLength + offset] }

        func word(_ offset: Int, _ order: ByteOrder = .bigEndian) -> UInt16 { report.word(at: Frame.headerLength + offset, order) }
        func bytes(_ range: Range<Int>) -> Data { report.bytes((range.lowerBound + Frame.headerLength)..<(range.upperBound + Frame.headerLength)) }
    }

    protocol FeatureReading: HIDConnection.Observation { var reading: Reading { get } }

    // --- [FRAMING]

    enum Frame: UInt8, CaseIterable, Sendable {
        case short = 0x10
        case long = 0x11

        static let headerLength = 4
        static let defaultAddress: UInt8 = 0xFF
        static let softwareMask: UInt8 = 0x0F
        static let registers: ClosedRange<UInt8> = 0x80...0x83
        static let registerError: UInt8 = 0x8F
        static let featureError: UInt8 = 0xFF

        var id: HIDReportID? { HIDReportID(rawValue: rawValue) }
        var capacity: Int { self == .short ? 3 : 16 }
        var length: Int { Self.headerLength + capacity }
    }

    package static func supports(_ descriptor: HIDConnection.Descriptor) -> Bool { Session.open(descriptor) != nil }

    static let vendorID: UInt32 = 0x046D
    public static let collections: [HIDDiscovery.ReportCollection] = usages.map { .init(vendorID: vendorID, usage: $0) }
    static let bluetoothPage: UInt16 = 0xFF43
    private static let usages: [HIDUsage] = [HIDUsage(page: 0xFF00, usage: 1), HIDUsage(page: 0xFF00, usage: 2)] + [0x0202, 0x0602, 0x1A02].map { HIDUsage(page: bluetoothPage, usage: $0) }

    static func isMessage(_ report: HIDReport) -> Bool { report.id.flatMap { Frame(rawValue: $0.rawValue) }?.length == report.wireBytes.count }
}

extension HIDPP.FeatureReading { var target: HIDConnection.Target { reading.target } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Receiver.Kind {
    fileprivate var linkObservation: (@Sendable (HIDPP.Receiver, ContinuousClock.Instant, Duration) async throws(DeviceError) -> Void)? {
        switch self {
        case .unifying: { receiver, deadline, timeout async throws(DeviceError) in try await receiver.observeLinks(until: deadline, restorationTimeout: timeout) }
        case .bolt, .lightspeed: nil
        }
    }
}

extension HIDConnection {
    public func monitorHIDPP(
        request: Duration, enumeration: Duration, onFailure: @Sendable (DeviceError) async -> Void, onDevice: @Sendable (HIDPP.Device, HIDPP.Slot?) async throws(DeviceError) -> Void,
        onEvent: @Sendable (Event) async -> Void
    ) async throws(DeviceError) {
        let stream = try events()
        var active: Set<Target> = []
        func refresh(_ receiver: HIDPP.Receiver, at position: UInt8? = nil) async throws(DeviceError) {
            let slots = try await receiver.slots(at: position, until: watch.now() + enumeration)
            let candidates = slots.compactMap { slot -> Result<HIDPP.Slot, DeviceError>? in
                switch (slot.occupancy, slot.pairing) {
                case (.paired, _) where slot.link != .offline: .success(slot)
                case (.unknown, .failure(let error)): .failure(error)
                case (.unknown, .success), (.paired, _), (.unpaired, _): nil
                }
            }
            try await candidates.async.forEach { candidate async throws(DeviceError) in
                try DeviceError.checkCancellation()
                switch candidate {
                case .success(let slot):
                    do throws(DeviceError) {
                        let device = try await receiver.device(in: slot, until: self.watch.now() + request)
                        try await onDevice(device, slot)
                        active.insert(device.target)
                    } catch { await onFailure(error) }
                case .failure(let error): await onFailure(error)
                }
            }
        }
        let endpoint = try await hidpp(until: watch.now() + request)
        switch endpoint {
        case .direct(let device):
            try await onDevice(device, nil)
            active.insert(device.target)
        case .receiver(let receiver):
            do { try await receiver.kind.linkObservation?(receiver, watch.now() + request, request) } catch { await onFailure(error) }
            try await refresh(receiver)
        }
        try await stream.forEach { event async throws(DeviceError) in
            try DeviceError.checkCancellation()
            await onEvent(event)
            let expired = active.intersection(event.expiredTargets)
            active.subtract(expired)
            switch (endpoint, event.notification?.kind) {
            case (.receiver(let receiver), .link(let position, let state, _)) where state != .offline && !active.contains(where: { $0.position == position }): try await refresh(receiver, at: position)
            case (.receiver(let receiver), .wireless) where !expired.isEmpty: try await refresh(receiver, at: event.notification?.target.position)
            case (.direct, .wireless) where !expired.isEmpty:
                switch try await self.hidpp(until: self.watch.now() + request) {
                case .direct(let device):
                    try await onDevice(device, nil)
                    active.insert(device.target)
                case .receiver: throw .staleTarget
                }
            default: return
            }
        }
    }

    public func hidpp(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP {
        try await transaction(to: target, until: deadline) { transaction async throws(DeviceError) in
            switch try transaction.session(HIDPP.Session.self, { $0.receiver }) {
            case let kind?: return .receiver(try await transaction.identify(kind))
            case nil: return .direct(try await transaction.device())
            }
        }
    }
}
