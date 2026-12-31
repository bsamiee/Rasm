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
        static func recognizes(_ descriptor: HIDConnection.Descriptor) -> Bool {
            let isListed = descriptor.vendorID == 0x258A && descriptor.productID.map(products.contains) == true
            return isListed && descriptor.usbInterfaceNumber == 2 && descriptor.wireLength(.feature, id: nil) == 64
        }

        init(_: HIDConnection.Descriptor) {}

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            let isKnown = request.type == .feature && request.wireBytes.starts(with: query)
            return isKnown ? [.init(use: .get(after: .milliseconds(50)), alternatives: [.fields([0x83], length: 64, offset: 5)])] : nil
        }
    }

    private static let query: [UInt8] = [0, 0, 2, 2, 0, 0x83]
    private static let products: [UInt32] = Array(0x2011...0x2014) + Array(0x2022...0x2025)
    public static var collections: [HIDDiscovery.ReportCollection] { products.map { .init(vendorID: 0x258A, productID: $0) } }

    public let target: HIDConnection.Target
    let session: Session
    let connection: HIDConnection

    public func battery(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Battery {
        try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in
            Battery(target: target, report: try await turn.query(HIDReport(.feature, id: nil, length: 64, payload: Self.query)))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection {
    public func gloriousWireless() throws(DeviceError) -> GloriousWireless { try peripheral(GloriousWireless.self) }
}
