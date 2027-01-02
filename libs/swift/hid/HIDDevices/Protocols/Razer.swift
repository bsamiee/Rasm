internal import CoreHID
private import Encoding
internal import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct Razer: HIDConnection.Peripheral {
    public enum Field: HIDConnection.Setting {
        case horizontalDPI
        case verticalDPI
    }

    public struct Axes: HIDConnection.Observation {
        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            public let x: UInt16?
            public let y: UInt16?
        }

        public let target: HIDConnection.Target
        public let report: HIDReport

        public var x: UInt16 { report.word(at: 9) }
        public var y: UInt16 { report.word(at: 11) }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.axes() }
    }

    public enum Status: UInt8, CaseIterable, Sendable {
        case busy = 1
        case success = 2
        case failed = 3
        case deviceTimeout = 4
        case unsupported = 5
    }

    private static let payload = 8..<88
    private static let length = payload.upperBound + 2
    fileprivate static let getDPI: UInt8 = 0x85
    private static let writeDPI: UInt8 = 0x05

    struct Session: HIDConnection.Session {
        static func open(_ descriptor: HIDConnection.Descriptor) -> Self? {
            collections.contains { $0.matches(descriptor) } && descriptor.usbInterfaceNumber == 0 && descriptor.wireLength(.feature, id: nil) == length ? Self() : nil
        }

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            let isKnown =
                request.type == .feature && request.wireBytes.count == length && request[0] == 0 && request[4] == 0 && request[5] <= payload.count && request[6] == 4
                && [getDPI, writeDPI].contains(request[7])
            return if isKnown {
                [
                    .init(
                        use: .get(after: .microseconds(600)),
                        alternatives: Status.allCases.map { status in
                            .init(status == .success ? .response : .error, fields: [status.rawValue, request[1], request[2], request[3], 0, nil, 4, request[7]], length: length)
                        }, isComplete: Self.isComplete)
                ]
            } else { nil }
        }

        @Sendable private static func isComplete(_ report: HIDReport) -> Bool {
            let isChecked = report[length - 1] == 0 && report[5] <= payload.count && report.bytes(2..<payload.upperBound).reduce(0, ^) == report[payload.upperBound]
            return isChecked && (report[0] != Status.success.rawValue || report[7] != getDPI || report[5] >= 5)
        }
    }

    public let target: HIDConnection.Target
    let connection: HIDConnection
    public let resolutions: ClosedRange<UInt16>

    public static let collections: [HIDDiscovery.ReportCollection] = [.init(vendorID: 0x1532, productID: 0x0084)]

    public func dpi(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Axes {
        try await transaction(until: deadline) { transaction async throws(DeviceError) in try await transaction.axes() }
    }

    public func setDPI(_ change: Axes.Change, expecting axes: Axes, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Axes, Axes.Change> {
        let requested = [change.x, change.y].compactMap(\.self)
        try DeviceError.require(!requested.isEmpty && requested.allSatisfy(resolutions.contains), .unsupportedReport)
        return try await connection.edit(change, of: target, expecting: axes, until: deadline) { live, _ throws(DeviceError) in
            let (x, y) = (try live.difference(change.x, expecting: axes) { $0.x }, try live.difference(change.y, expecting: axes) { $0.y })
            let request = Self.request(Self.writeDPI, [1] + (x ?? live.x).bytes(.bigEndian) + (y ?? live.y).bytes(.bigEndian) + [0, 0])
            let fields = [x.map { _ in Field.horizontalDPI }, y.map { _ in .verticalDPI }].compactMap(\.self)
            return fields.isEmpty ? [] : [.report(request, fields: fields)]
        }
    }

    fileprivate static func request(_ command: UInt8, _ arguments: [UInt8]) -> HIDReport {
        let bytes = ([0, 0x3F, 0, 0, 0, 7, 4, command] + arguments).padded(to: payload.upperBound)
        return HIDReport(type: .feature, id: nil, payload: Data(bytes + [bytes.dropFirst(2).reduce(0, ^), 0]))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.Transaction { fileprivate func axes() async throws(DeviceError) -> Razer.Axes { Razer.Axes(target: target, report: try await query(Razer.request(Razer.getDPI, [0]))) } }

extension Razer {
    public init(_ connection: HIDConnection, resolutions: ClosedRange<UInt16> = 100...20_000) throws(DeviceError) {
        self.init(target: try connection.recognized(Session.self).target, connection: connection, resolutions: resolutions)
    }
}
