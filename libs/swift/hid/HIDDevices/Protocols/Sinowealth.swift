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
        static func recognizes(_ descriptor: HIDConnection.Descriptor) -> Bool {
            let isConfigured = [4, 6].contains { descriptor.wireLength(.feature, id: HIDReportID(rawValue: $0)) != nil }
            let isFramed = descriptor.wireLength(.feature, id: HIDReportID(rawValue: 5)) == 6
            return descriptor.vendorID == 0x258A && [0x0036, 0x0051].contains(descriptor.productID) && isConfigured && isFramed && descriptor.supports(.genericDesktop(.keyboard))
        }

        init(_: HIDConnection.Descriptor) {}

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            switch (request.type, request.id?.rawValue, request.payload.first, request.payload.dropFirst().first) {
            case (.feature, 5, 2, let slot?) where slot != 0: []
            case (.feature, 5, let command?, _) where command == 1 || command == 2: [.init(use: .get(after: .zero), alternatives: [.fields([command], id: 5, length: 6, offset: 1)])]
            default: nil
            }
        }
    }

    public static var collections: [HIDDiscovery.ReportCollection] { [0x0036, 0x0051].map { .init(vendorID: 0x258A, productID: $0, usage: .genericDesktop(.keyboard)) } }

    public let target: HIDConnection.Target
    let session: Session
    let connection: HIDConnection

    public func activeProfile(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Profile {
        try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in try await turn.activeProfile() }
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

extension HIDConnection.Turn {
    fileprivate func activeProfile() async throws(DeviceError) -> Sinowealth.Profile {
        let firmware = try await query(Sinowealth.request([1])).bytes(2..<6)
        let slots: UInt8? =
            switch (connection.descriptor.productID, String(data: firmware, encoding: .ascii)) {
            case (0x0036, "V103"): 1
            case (0x0051, "2642"): 2
            default: nil
            }
        return Sinowealth.Profile(target: target, firmware: firmware, slots: slots, report: try await query(Sinowealth.request([2])))
    }
}

extension HIDConnection { public func sinowealth() throws(DeviceError) -> Sinowealth { try peripheral(Sinowealth.self) } }
