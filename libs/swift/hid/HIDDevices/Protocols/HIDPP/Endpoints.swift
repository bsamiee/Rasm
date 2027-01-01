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
        public enum Kind: Sendable {
            case link(position: UInt8, state: Slot.Link, productID: UInt16?)
            case wireless(status: UInt8, request: UInt8, reason: UInt8)
            case battery(Battery.Status)
            case hapticStatus(HIDPP.Haptics.Status)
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
        var parameters: Data { report.bytes(Frame.headerLength..<width) }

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

        var capacity: Int { self == .short ? 3 : 16 }
        var length: Int { Self.headerLength + capacity }
    }

    static let vendorID: UInt32 = 0x046D
    public static let collections: [HIDDiscovery.ReportCollection] = usages.map { .init(vendorID: vendorID, usage: $0) }
    private static let usages: [HIDUsage] = [HIDUsage(page: 0xFF00, usage: 1), HIDUsage(page: 0xFF00, usage: 2)] + [0x0202, 0x0602, 0x1A02].map { HIDUsage(page: 0xFF43, usage: $0) }

    static func isMessage(_ report: HIDReport) -> Bool { report.id.flatMap { Frame(rawValue: $0.rawValue) }?.length == report.wireBytes.count }
}

extension HIDPP.FeatureReading { var target: HIDConnection.Target { reading.target } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection {
    public func hidpp(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP {
        try await turn(to: target, until: deadline) { turn async throws(DeviceError) in
            switch try turn.session(HIDPP.Session.self, { $0.receiver }) {
            case let kind?: return .receiver(try await turn.identify(kind))
            case nil: return .direct(try await turn.device())
            }
        }
    }
}
