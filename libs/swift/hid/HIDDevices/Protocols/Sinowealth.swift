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

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.activeProfile() }
    }

    struct Session: HIDConnection.Session {
        static func open(_ descriptor: HIDConnection.Descriptor) -> Self? {
            let isConfigured = [4, 6].contains { descriptor.wireLength(.feature, id: HIDReportID(rawValue: $0)) != nil }
            let isFramed = descriptor.wireLength(.feature, id: HIDReportID(rawValue: 5)) == 6
            return isConfigured && isFramed && collections.contains { $0.matches(descriptor) } ? Self() : nil
        }

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            switch (request.type, request.id?.rawValue, request.payload.first, request.payload.dropFirst().first) {
            case (.feature, 5, 2, let slot?) where slot != 0: []
            case (.feature, 5, let command?, _) where command == 1 || command == 2: [.init(use: .get(after: .zero), alternatives: [.fields([command], id: 5, length: 6, offset: 1)])]
            default: nil
            }
        }
    }

    public let target: HIDConnection.Target
    let connection: HIDConnection

    fileprivate static let models: [(productID: UInt32, firmware: Data, slots: UInt8)] = [(0x0036, Data("V103".utf8), 1), (0x0051, Data("2642".utf8), 2)]
    public static let collections: [HIDDiscovery.ReportCollection] = models.map { .init(vendorID: 0x258A, productID: $0.productID, usage: .genericDesktop(.keyboard)) }

    public func activeProfile(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Profile {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.activeProfile() }
    }

    public func selectProfile(_ slot: UInt8, expecting profile: Profile, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Profile, UInt8> {
        try DeviceError.require(slot > 0 && slot <= profile.slots ?? 0, .unsupportedReport)
        return try await connection.edit(slot, of: target, expecting: profile, until: deadline) { live, _ throws(DeviceError) in
            try DeviceError.require(live.firmware == profile.firmware, .conflict)
            return try live.difference(slot, expecting: profile) { $0.slot }.map { [.report(Self.request([2, $0]), fields: [Field.profile])] } ?? []
        }
    }

    fileprivate static func request(_ payload: [UInt8]) -> HIDReport { HIDReport(.feature, id: 5, length: 6, payload: payload) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection { public func sinowealth() throws(DeviceError) -> Sinowealth { try Sinowealth(target: recognized(Sinowealth.Session.self).target, connection: self) } }

extension HIDConnection.Turn {
    fileprivate func activeProfile() async throws(DeviceError) -> Sinowealth.Profile {
        let firmware = try await query(Sinowealth.request([1])).bytes(2..<6)
        let slots = Sinowealth.models.first { $0.productID == connection.descriptor.productID && $0.firmware == firmware }?.slots
        return Sinowealth.Profile(target: target, firmware: firmware, slots: slots, report: try await query(Sinowealth.request([2])))
    }
}
