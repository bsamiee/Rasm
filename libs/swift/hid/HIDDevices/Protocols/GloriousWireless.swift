internal import CoreHID

// --- [TYPES] ---------------------------------------------------------------------------

public struct GloriousWireless: HIDConnection.Peripheral {
    public struct Battery: Sendable {
        public let target: HIDConnection.Target
        public let report: HIDReport

        public var status: UInt8 { report[0] }
        public var percentage: UInt8? { status == 0xA1 && report[7] <= 100 ? report[7] : nil }
    }

    struct Session: HIDConnection.Session {
        static func open(_ descriptor: HIDConnection.Descriptor) -> Self? {
            collections.contains { $0.matches(descriptor) } && descriptor.usbInterfaceNumber == 2 && descriptor.wireLength(.feature, id: nil) == length ? Self() : nil
        }

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            let isKnown = request.type == .feature && request.wireBytes.starts(with: query)
            return isKnown ? [.init(use: .get(after: .milliseconds(50)), alternatives: [.init(fields: [query.last], length: length, offset: query.count - 1)])] : nil
        }
    }

    private static let length = 64
    private static let query: [UInt8] = [0, 0, 2, 2, 0, 0x83]

    public let target: HIDConnection.Target
    let connection: HIDConnection

    public static let collections: [HIDDiscovery.ReportCollection] = [UInt32(0x2011)...0x2014, 0x2022...0x2025].joined().map { .init(vendorID: 0x258A, productID: $0) }

    public func battery(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Battery {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in
            Battery(target: target, report: try await transaction.query(HIDReport(.feature, id: nil, length: Self.length, payload: Self.query)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GloriousWireless { public init(_ connection: HIDConnection) throws(DeviceError) { self.init(target: try connection.recognized(Session.self).target, connection: connection) } }
