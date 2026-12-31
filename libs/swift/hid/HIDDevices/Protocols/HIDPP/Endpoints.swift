internal import CoreHID
private import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum HIDPP: Sendable {
    case direct(Device)
    case receiver(Receiver)

    public struct Centurion: Sendable {
        public enum Route: Sendable {
            case direct
            case addressed(UInt8)
        }

        public let report: HIDReport
        private let offset: Int

        public var address: UInt8? { offset == 2 ? report[1] : nil }
        public var flags: UInt8 { report[offset + 1] }
        public var feature: UInt8 { report[offset + 2] }
        public var function: UInt8 { report[offset + 3] }
        public var payload: Data { report.bytes((offset + 2)..<(offset + 1 + Int(report[offset]))) }

        public init(_ report: HIDReport, route: Route) throws(DeviceError) {
            let offset =
                switch (route, report.id?.rawValue) {
                case (.direct, 0x51): 1
                case (.addressed(let address), 0x50) where report.wireBytes.dropFirst().first == address: 2
                default: throw .unsupportedRoute
                }
            let isComplete = report.wireBytes.count == 64 && (3..<(64 - offset)).contains(Int(report[offset]))
            try DeviceError.require(isComplete, .malformed(report.wireBytes, offset: offset))
            (self.report, self.offset) = (report, offset)
        }
    }

    public struct Device: Sendable {
        public let target: HIDConnection.Target
        public let version: Version
        public let wirelessStatus: Result<Feature?, DeviceError>
        public let pairingUnit: Result<Identity.Unit?, DeviceError>?
        let connection: HIDConnection
    }

    public struct Event: HIDConnection.Notification {
        public enum Kind: Sendable {
            case link(position: UInt8, state: Slot.Link, productID: UInt16?)
            case wireless(status: UInt8, request: UInt8, reason: UInt8)
            case battery(Battery.Status)
            case hostRequest(from: UInt8, to: UInt8)
            case wheel(Wheel.Movement)
            case wheelSwitch(UInt8)
            case thumbwheel(Thumbwheel.Movement)
            case pressed([UInt16])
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
        var parameters: Data { report.bytes(4..<width) }

        subscript(offset: Int) -> UInt8 { report[4 + offset] }

        subscript(ifPresent offset: Int) -> UInt8? { report[ifPresent: 4 + offset] }

        func word(_ offset: Int, _ order: ByteOrder = .bigEndian) -> UInt16 { report.word(at: 4 + offset, order) }

        func bytes(_ range: Range<Int>) -> Data { report.bytes((range.lowerBound + 4)..<(range.upperBound + 4)) }
    }

    protocol FeatureReading: HIDConnection.Observation { var reading: Reading { get } }

    // --- [FRAMING]

    static var usages: [HIDUsage] { [HIDUsage(page: 0xFF00, usage: 1), HIDUsage(page: 0xFF00, usage: 2)] + [0x0202, 0x0602, 0x1A02].map { HIDUsage(page: 0xFF43, usage: $0) } }

    public static var collections: [HIDDiscovery.ReportCollection] { usages.map { .init(vendorID: 0x046D, usage: $0) } }

    static func length(_ id: UInt8) -> Int { id == 0x10 ? 7 : 20 }

    static func isMessage(_ report: HIDReport) -> Bool { report.id.map { [0x10, 0x11].contains($0.rawValue) && report.wireBytes.count == length($0.rawValue) } == true }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.FeatureReading { var target: HIDConnection.Target { reading.target } }

extension HIDConnection {
    public func hidpp(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP {
        try await turn(to: target, until: deadline) { turn async throws(DeviceError) in
            switch try turn.session(HIDPP.Session.self, { $0.receiver }) {
            case let kind?: return .receiver(try await turn.identify(kind))
            case nil:
                let version = try await turn.ping(turn.target)
                let subject = try turn.session(HIDPP.Session.self) { session throws(DeviceError) in try session.open(version, on: self.id) }
                return .direct(try await turn.device(subject, version: version))
            }
        }
    }
}

extension HIDPP.Device {
    func turn<Value: Sendable>(until deadline: ContinuousClock.Instant, _ operation: @Sendable (HIDConnection.Turn) async throws(DeviceError) -> Value) async throws(DeviceError) -> Value {
        try await connection.turn(to: target, until: deadline, operation)
    }
}
