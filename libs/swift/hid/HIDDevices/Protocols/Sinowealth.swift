internal import CoreHID
private import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct Sinowealth: HIDConnection.Peripheral {
    public enum Field: HIDConnection.Setting { case profile }

    public struct Profile: HIDConnection.Observation {
        public let target: HIDConnection.Target
        public let firmware: Data
        public let slots: UInt8?
        public let report: HIDReport

        public var slot: UInt8 { report[2] }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.activeProfile() }
    }

    private static let commandID = HIDReportID(rawValue: 5)
    fileprivate static let length = 6

    struct Session: HIDConnection.Session {
        static func open(_ descriptor: HIDConnection.Descriptor) -> Self? {
            let isConfigured = [4, 6].contains { descriptor.wireLength(.feature, id: HIDReportID(rawValue: $0)) != nil }
            let isFramed = descriptor.wireLength(.feature, id: commandID) == length
            return isConfigured && isFramed && collections.contains { $0.matches(descriptor) } ? Self() : nil
        }

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            switch (request.type, request.id, request.payload.first, request.payload.dropFirst().first) {
            case (.feature, commandID, 2, let slot?) where slot != 0: []
            case (.feature, commandID, let command?, _) where command == 1 || command == 2:
                [.init(use: .get(after: .zero), alternatives: [.init(fields: [command], id: request.id, length: length, offset: 1)])]
            default: nil
            }
        }
    }

    public let target: HIDConnection.Target
    let connection: HIDConnection

    fileprivate static let models: [(productID: UInt32, firmware: Data, slots: UInt8)] = [(0x0036, Data("V103".utf8), 1), (0x0051, Data("2642".utf8), 2)]
    public static let collections: [HIDDiscovery.ReportCollection] = models.map { .init(vendorID: 0x258A, productID: $0.productID, usage: .genericDesktop(.keyboard)) }

    public func activeProfile(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Profile {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in try await transaction.activeProfile() }
    }

    public func selectProfile(_ slot: UInt8, expecting profile: Profile, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Profile, UInt8> {
        try DeviceError.require(slot > 0 && slot <= profile.slots ?? 0, .unsupportedReport)
        return try await connection.edit(slot, of: target, expecting: profile, until: deadline) { live, _ throws(DeviceError) in
            try DeviceError.require(live.firmware == profile.firmware, .conflict)
            return try live.difference(slot, expecting: profile) { $0.slot }.map { [.report(Self.request([2, $0]), fields: [Field.profile])] } ?? []
        }
    }

    fileprivate static func request(_ payload: [UInt8]) -> HIDReport { HIDReport(.feature, id: commandID, length: length, payload: payload) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sinowealth { public init(_ connection: HIDConnection) throws(DeviceError) { self.init(target: try connection.recognized(Session.self).target, connection: connection) } }

extension HIDConnection.Transaction {
    fileprivate func activeProfile() async throws(DeviceError) -> Sinowealth.Profile {
        let firmware = try await query(Sinowealth.request([1])).bytes(2..<Sinowealth.length)
        let slots = Sinowealth.models.first { $0.productID == connection.descriptor.productID && $0.firmware == firmware }?.slots
        return Sinowealth.Profile(target: target, firmware: firmware, slots: slots, report: try await query(Sinowealth.request([2])))
    }
}
