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

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.axes() }
    }

    public enum Status: UInt8, CaseIterable, Sendable {
        case busy = 1
        case success = 2
        case failed = 3
        case deviceTimeout = 4
        case unsupported = 5
    }

    struct Session: HIDConnection.Session {
        static func recognizes(_ descriptor: HIDConnection.Descriptor) -> Bool {
            descriptor.vendorID == 0x1532 && descriptor.productID == 0x0084 && descriptor.usbInterfaceNumber == 0 && descriptor.wireLength(.feature, id: nil) == 90
        }

        init(_: HIDConnection.Descriptor) {}

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            let bytes = request.wireBytes.padded(to: 90)
            let isKnown = request.type == .feature && request.wireBytes.count == 90 && bytes[5] <= 80 && bytes[6] == 4 && [0x85, 0x05].contains(bytes[7])
            let alternatives = Status.allCases.map { status in
                HIDReport.Reply.fields([status.rawValue, bytes[1], bytes[2], bytes[3], 0, nil, 4, bytes[7]], length: 90, isRefusal: status != .success)
            }
            return isKnown ? [.init(use: .get(after: .microseconds(600)), alternatives: alternatives, isComplete: Self.isComplete)] : nil
        }

        @Sendable private static func isComplete(_ report: HIDReport) -> Bool {
            let isChecked = report[89] == 0 && report[5] <= 80 && report.bytes(2..<88).reduce(0, ^) == report[88]
            return isChecked && (report[0] != Status.success.rawValue || report[7] != 0x85 || report[5] >= 5)
        }
    }

    public static var collections: [HIDDiscovery.ReportCollection] { [.init(vendorID: 0x1532, productID: 0x0084)] }

    public let target: HIDConnection.Target
    let session: Session
    let connection: HIDConnection

    public func dpi(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Axes {
        try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in try await turn.axes() }
    }

    public func setDPI(_ change: Axes.Change, expecting axes: Axes, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Edit<Axes, Axes.Change> {
        let requested = [change.x, change.y].compactMap(\.self)
        try DeviceError.require(!requested.isEmpty && requested.allSatisfy { (100...20_000).contains($0) }, .unsupportedReport)
        return try await connection.edit(change, of: target, expecting: axes, until: deadline) { live, _ throws(DeviceError) in
            let (x, y) = (try live.difference(change.x, expecting: axes) { $0.x }, try live.difference(change.y, expecting: axes) { $0.y })
            let request = Self.request(0x05, [1] + (x ?? live.x).bytesBE + (y ?? live.y).bytesBE + [0, 0])
            let fields = [x.map { _ in Field.horizontalDPI }, y.map { _ in .verticalDPI }].compactMap(\.self)
            return fields.isEmpty ? [] : [.report(request, fields: fields)]
        }
    }

    fileprivate static func request(_ command: UInt8, _ arguments: [UInt8]) -> HIDReport {
        let bytes = ([0, 0x3F, 0, 0, 0, 7, 4, command] + arguments).padded(to: 88)
        return HIDReport(type: .feature, id: nil, payload: Data(bytes + [bytes.dropFirst(2).reduce(0, ^), 0]))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.Turn {
    fileprivate func axes() async throws(DeviceError) -> Razer.Axes { Razer.Axes(target: target, report: try await query(Razer.request(0x85, [0]))) }
}

extension HIDConnection {
    public func razer() throws(DeviceError) -> Razer { try peripheral(Razer.self) }
}
