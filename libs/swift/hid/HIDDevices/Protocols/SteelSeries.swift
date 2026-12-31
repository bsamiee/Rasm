internal import CoreHID
private import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct SteelSeries: Sendable {
    public enum PollingRate: UInt8, CaseIterable, Sendable {
        case hz125 = 3
        case hz250 = 2
        case hz500 = 1
        case hz1000 = 0
    }

    public struct Battery: Sendable {
        public enum Layout: Sendable {
            case steps
            case percentageAboveSteps
        }

        public let target: HIDConnection.Target
        public let report: HIDReport
        public let receivedAt: ContinuousClock.Instant
        public let layout: Layout
        public let attributed: Bool

        public var rawValue: UInt8 { report[1] }
        public var charging: Bool { rawValue & 0x80 != 0 }

        public var percentage: UInt8? {
            switch rawValue & 0x7F {
            case let step where (1...21).contains(step): (step - 1) * 5
            case let level where (22...100).contains(level) && layout == .percentageAboveSteps: level
            default: nil
            }
        }
    }

    struct Session: HIDConnection.Session {
        let isWireless: Bool
        let input: Int
        let output: Int

        init(_ descriptor: HIDConnection.Descriptor) {
            isWireless = descriptor.productID.map(receivers.contains) == true
            (input, output) = (descriptor.wireLength(.input, id: nil) ?? 0, descriptor.wireLength(.output, id: nil) ?? 0)
        }

        static func recognizes(_ descriptor: HIDConnection.Descriptor) -> Bool {
            let isListed = descriptor.vendorID == 0x1038 && descriptor.productID.map((cables + receivers).contains) == true
            let session = Self(descriptor)
            return isListed && descriptor.usbInterfaceNumber == 3 && descriptor.supports(usage) && session.input >= 2 && session.output >= 2
        }

        func request(_ command: UInt8, _ arguments: UInt8...) -> HIDReport { HIDReport(.output, id: nil, length: output, payload: [isWireless ? command | 0x40 : command] + arguments) }

        func replies(to request: HIDReport, at _: HIDConnection.Target) -> [HIDConnection.Expectation]? {
            let code = request.type == .output ? request.wireBytes.first.flatMap { ($0 & 0x40 != 0) == isWireless ? $0 : nil } : nil
            return switch (code.map { $0 & ~0x40 }, code) {
            case (0x92, let code?) where isWireless: [.init(use: .wait, alternatives: [.fields([code], length: input)])]
            case (0x92, _): [.init(use: .sample, alternatives: [.fields(length: input)])]
            case (0x2B, _), (0x11, _): [.init(use: .observe(.interrupt), alternatives: [.fields(length: input)])]
            default: nil
            }
        }
    }

    private static let cables: [UInt32] = [0x183A, 0x187A]
    private static let receivers: [UInt32] = [0x1838, 0x1878]

    public let target: HIDConnection.Target
    let session: Session
    let connection: HIDConnection

    public static var collections: [HIDDiscovery.ReportCollection] { (cables + receivers).map { .init(vendorID: 0x1038, productID: $0, usage: usage) } }
    private static var usage: HIDUsage { HIDUsage(page: 0xFFC0, usage: nil) }

    public var wireless: Bool { session.isWireless }

    public func battery(layout: Battery.Layout = .steps, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Battery {
        let deadline = min(deadline, connection.watch.now().advanced(by: .milliseconds(200)))
        return try await connection.turn(to: target, until: deadline) { turn async throws(DeviceError) in
            let answer = try await turn.submit(session.request(0x92))
            let report = try DeviceError.require(answer.report, or: .unanswered)
            return Battery(target: target, report: report, receivedAt: answer.event?.receivedAt ?? connection.watch.now(), layout: layout, attributed: wireless)
        }
    }

    public func setPollingRate(_ rate: PollingRate, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Submission {
        try await connection.send(session.request(0x2B, rate.rawValue), to: target, until: deadline)
    }

    public func save(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Submission { try await connection.send(session.request(0x11, 0), to: target, until: deadline) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection { public func steelSeries() throws(DeviceError) -> SteelSeries { try SteelSeries(target: target, session: recognized(SteelSeries.Session.self), connection: self) } }
