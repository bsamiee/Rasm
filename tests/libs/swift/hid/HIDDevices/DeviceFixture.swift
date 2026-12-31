internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

let deadline = ContinuousClock().systemEpoch + .seconds(60)
let allReports = HIDConnection.Selection(capacity: 128, reportIDs: [HIDReportID.allReports])

let interruptions: [(error: DeviceError, interrupt: @Sendable (DeviceFixture, Task<Void, any Error>) async -> Void)] = [
    (.cancelled, { _, work in work.cancel() }), (.deadline, { fixture, work in await fixture.elapsing(.milliseconds(40)) { _ = await work.result } })
]

// --- [PACKETS]

func reportIDs(_ range: ClosedRange<UInt8>) -> ClosedRange<HIDReportID> {
    var (lower, upper) = (HIDReportID.allReports.lowerBound, HIDReportID.allReports.upperBound)
    (lower.rawValue, upper.rawValue) = (range.lowerBound, range.upperBound)
    return lower...upper
}

func wire(_ text: String, answering request: Data = Data(), length: Int = 0) -> Data {
    let (tag, nonce) = (max(1, request.dropFirst(3).first.map { byte in byte & 15 } ?? 1), max(1, request.dropFirst(6).first ?? 1))
    let values = text.split(separator: " ").reduce(into: [UInt8]()) { values, token in
        let next: [UInt8] =
            switch (token.first, token.last) {
            case ("@", _): Array(repeating: 0, count: (Int(token.dropFirst()) ?? 0) - values.count)
            case ("n", _): [nonce]
            case (_, "t"): [(UInt8(token.prefix(1), radix: 16) ?? 0) << 4 | tag]
            default: [UInt8(token, radix: 16) ?? 0]
            }
        values += next
    }
    return Data(values) + Data(repeating: 0, count: max(0, length - values.count))
}

func report(_ text: String, _ type: HIDReportType = .input) -> HIDReport {
    let bytes = wire(text)
    return HIDReport(type: type, id: HIDReportID(rawValue: bytes[0]), payload: bytes.dropFirst())
}

func hex(_ bytes: Data) -> String { bytes.map { byte in unsafe String(format: "%02X", byte) }.joined(separator: " ") }

// --- [DEVICES]

func device(
    _ vendorID: UInt32, _ productID: UInt32, usage: (page: UInt16, id: UInt16) = (0xFF00, 1), input: KeyValuePairs<UInt8?, Int> = [:], output: KeyValuePairs<UInt8?, Int> = [:],
    feature: KeyValuePairs<UInt8?, Int> = [:], interface: UInt8? = nil, serial: String? = nil
) -> HIDConnection.Descriptor {
    let fields = [(UInt8(0x81), input), (UInt8(0x91), output), (UInt8(0xB1), feature)].flatMap { item, reports -> [UInt8] in
        reports.flatMap { id, length -> [UInt8] in
            let count = UInt16(length - (id == nil ? 0 : 1))
            return (id.map { id in [0x85, id] } ?? []) + [0x96, UInt8(truncatingIfNeeded: count), UInt8(count >> 8), 0x09, 0x01, item, 0x02]
        }
    }
    let collection = [0x06, UInt8(truncatingIfNeeded: usage.page), UInt8(usage.page >> 8), 0x0A, UInt8(truncatingIfNeeded: usage.id), UInt8(usage.id >> 8), 0xA1, 0x01, 0x75, 0x08]
    return HIDConnection.Descriptor(bytes: Data(collection + fields + [0xC0]), vendorID: vendorID, productID: productID, usbInterfaceNumber: interface, transport: .usb, serialNumber: serial)
}

extension HIDConnection.Client {
    static func supplied(
        _ descriptor: HIDConnection.Descriptor = .init(bytes: keyboardDescriptor), elements: [HIDConnection.Element] = [], transport: HIDConnection.Transport = .updating { _ in .missing },
        close: @escaping @Sendable () async throws(DeviceError) -> Void = {}
    ) -> Self {
        Self(
            descriptor: descriptor, elements: elements, transport: transport, seize: { admit throws(DeviceError) in try admit() }, monitor: { _, admit throws(DeviceError) in try admit() },
            close: close)
    }
}

extension HIDConnection.Transport {
    static func updating(_ update: @escaping @Sendable (HIDConnection.Update) async throws(DeviceError) -> HIDConnection.Outcome) -> Self {
        Self(
            send: { _, _ throws(DeviceError) in throw .unsupportedReport }, report: { _, _, _ throws(DeviceError) in throw .unsupportedReport },
            update: { step, admit async throws(DeviceError) in
                _ = try admit()
                return try await update(step)
            })
    }
}

// --- [OPENINGS]

struct Hold: Sendable {
    let entered = Deferred<Void, Never>()
    let release = Deferred<Void, DeviceError>()

    func wait() async throws(DeviceError) {
        entered.resolve()
        try await release.wait().get()
    }
}

struct DeviceFixture: Sendable {
    let registry: HIDDiscovery.Registry
    let clock: HeldClock
    private let sleeps: AsyncStream<Call<Duration, Void>>

    init(registry: HIDDiscovery.Registry = HIDDiscovery.Registry(), elapsing delays: Set<Duration> = [.microseconds(600), .milliseconds(50)]) {
        let (sleeps, pause) = Call<Duration, Void>.held()
        (self.registry, self.sleeps) = (registry, sleeps)
        clock = HeldClock { duration in
            let wait = delays.contains(duration) ? nil : pause
            try await wait?(duration)
        }
    }

    @discardableResult func elapsing<Value>(_ delay: Duration, _ body: () async throws -> Value) async rethrows -> Value {
        async let _: Void = sleeps.filter { call in call.input == delay }.forEach { call in call.answer() }
        return try await body()
    }

    func reached(_ delay: Duration, when waiting: @Sendable () -> Bool = { true }) async { _ = await sleeps.first { call in call.input == delay && waiting() } }

    func discovery(onCancel: @escaping @Sendable () -> Void = {}) -> HIDDiscovery { HIDDiscovery(registry: registry, clock: clock, cancel: onCancel) }

    @discardableResult func open<Value: Sendable>(
        _ descriptor: HIDConnection.Descriptor = .init(bytes: keyboardDescriptor), id: UInt64 = 41, object: UInt64? = 101, elements: [HIDConnection.Element] = [],
        observing selection: HIDConnection.Selection? = nil, until limit: ContinuousClock.Instant = deadline,
        transport: @escaping @Sendable (HIDConnection) -> HIDConnection.Transport = { _ in .updating { _ in .missing } }, _ body: @escaping @Sendable (HIDConnection) async throws -> Value
    ) async throws -> Value {
        let devices = discovery()
        defer { devices.cancel() }
        let attachment = try devices.attach(id, object: object) { connection in .supplied(descriptor, elements: elements, transport: transport(connection)) }
        return try await devices.open(attachment, observing: selection, until: limit, body)
    }
}

extension HIDDiscovery {
    @discardableResult func attach(
        _ id: UInt64 = 41, object: UInt64? = nil, open: @escaping @Sendable (HIDConnection) async throws(DeviceError) -> HIDConnection.Client = { _ in .supplied() }
    ) throws -> Attachment { try #require(watch.match(.reportCollection(.init(vendorID: 0x1234, productID: 0x5678)), deviceID: id, object: object, open: open)) }

    @discardableResult func open<Value: Sendable>(
        _ attachment: Attachment, observing selection: HIDConnection.Selection? = nil, until limit: ContinuousClock.Instant = deadline,
        _ body: @escaping @Sendable (HIDConnection) async throws -> Value
    ) async throws -> Value {
        let classified: @Sendable (HIDConnection) async throws(DeviceError) -> Value = { connection async throws(DeviceError) in
            do { return try await body(connection) } catch { throw DeviceError(classifying: error) }
        }
        let access = selection.map { selection in HIDConnection.Access<Void>.observing { _, _ in (selection, ()) } }
        do throws(DeviceError) {
            switch access {
            case nil: return try await withConnection(to: attachment, until: limit, classified)
            case let access?: return try await withConnection(to: attachment, access: access, until: limit) { connection, _ async throws(DeviceError) in try await classified(connection) }
            }
        } catch .underlying(let failure) { throw failure }
    }
}

// --- [CONVERSATIONS]

struct Exchange: ExpressibleByStringInterpolation, Sendable {
    fileprivate let direction: String
    fileprivate let request: String
    fileprivate let replies: [String]
    fileprivate var perform: @Sendable (HIDConnection, Data) async throws(DeviceError) -> Void = { _, _ in }

    init(stringLiteral text: String) {
        let sides = text.components(separatedBy: " > ")
        direction = ["set", "get"].first { verb in text.hasPrefix(verb) } ?? "send"
        request = String(sides[0].dropFirst(direction == "send" ? 0 : 4))
        replies = sides.dropFirst().flatMap { replies in replies.components(separatedBy: " | ") }
    }

    func performing(_ perform: @escaping @Sendable (HIDConnection, _ request: Data) async throws(DeviceError) -> Void) -> Self {
        var exchange = self
        exchange.perform = perform
        return exchange
    }

    func then(_ perform: @escaping @Sendable (HIDConnection) async throws(DeviceError) -> Void) -> Self { performing { connection, _ async throws(DeviceError) in try await perform(connection) } }
    func failing(with error: DeviceError) -> Self { then { _ throws(DeviceError) in throw error } }
}

final class Conversation: Sendable {
    let fixture: DeviceFixture
    private let descriptor: HIDConnection.Descriptor
    private let script: [Exchange]
    private let admitting: @Sendable (HIDConnection, HIDReport) async -> Void
    private let log = Mutex<(sent: [String], expected: [String], budgets: [Duration])>(([], [], []))

    init(
        with descriptor: HIDConnection.Descriptor, _ script: [Exchange]..., on fixture: DeviceFixture = DeviceFixture(),
        admitting: @escaping @Sendable (HIDConnection, HIDReport) async -> Void = { _, _ in }
    ) { (self.descriptor, self.script, self.fixture, self.admitting) = (descriptor, Array(script.joined()), fixture, admitting) }

    var budgets: [Duration] { log.withLock(\.budgets) }
    var count: Int { log.withLock(\.sent.count) }

    @discardableResult func open<Value: Sendable>(
        observing selection: HIDConnection.Selection? = nil, id: UInt64 = 41, object: UInt64? = 101, until limit: ContinuousClock.Instant = deadline,
        _ body: @escaping @Sendable (HIDConnection) async throws -> Value
    ) async throws -> Value {
        defer {
            let (sent, expected) = log.withLock { log in (log.sent, log.expected) }
            expectNoDifference(sent, expected + script.dropFirst(expected.count).map { exchange in "\(exchange.direction) \(exchange.request)" })
        }
        return try await fixture.open(descriptor, id: id, object: object, observing: selection, until: limit, transport: transport, body)
    }

    @discardableResult func mouse<Value: Sendable>(observing selection: HIDConnection.Selection? = nil, _ body: @escaping @Sendable (HIDPP.Device) async throws -> Value) async throws -> Value {
        try await open(observing: selection) { connection in
            switch try await connection.hidpp(until: deadline) {
            case .direct(let mouse): try await body(mouse)
            case .receiver: throw DeviceError.unsupportedRoute
            }
        }
    }

    @discardableResult func receiver<Value: Sendable>(observing selection: HIDConnection.Selection? = nil, _ body: @escaping @Sendable (HIDPP.Receiver) async throws -> Value) async throws -> Value {
        try await open(observing: selection) { connection in
            switch try await connection.hidpp(until: deadline) {
            case .receiver(let receiver): try await body(receiver)
            case .direct: throw DeviceError.unsupportedRoute
            }
        }
    }

    private func take(_ direction: String, _ bytes: Data, length: Int, within budget: Duration) throws(DeviceError) -> Exchange {
        let line = "\(direction) \(hex(bytes))"
        let exchange = log.withLock { log -> Exchange? in
            let next = script.dropFirst(log.sent.count).first
            let expected = next.map { exchange in "\(exchange.direction) \(hex(wire(exchange.request, answering: bytes, length: length)))" } ?? "nothing"
            log.sent.append(line)
            log.expected.append(expected)
            log.budgets.append(budget)
            return expected == line ? next : nil
        }
        switch exchange {
        case let exchange?: return exchange
        case nil: throw .unsupportedReport
        }
    }

    @Sendable private func transport(_ connection: HIDConnection) -> HIDConnection.Transport {
        HIDConnection.Transport(
            send: { [self] report, admit async throws(DeviceError) in
                await admitting(connection, report)
                let (budget, request, length) = (try admit(), Data(report.wireBytes), descriptor.wireLength(report.type, id: report.id) ?? 0)
                let exchange = try take(report.type == .feature ? "set" : "send", request, length: length, within: budget)
                exchange.replies.forEach { reply in connection.deliver(reply, answering: request) }
                try await exchange.perform(connection, request)
            },
            report: { [self] type, id, admit async throws(DeviceError) in
                let exchange = try take("get", Data([id?.rawValue].compactMap(\.self)), length: 0, within: admit())
                try await exchange.perform(connection, Data())
                let answer = exchange.replies.first ?? ""
                return wire(answer.replacing(" !", with: ""), length: answer.hasSuffix("!") ? 0 : descriptor.wireLength(type, id: id) ?? 0)
            }, update: { _, _ in .missing })
    }
}

extension HIDConnection {
    func deliver(_ text: String, answering request: Data = Data(), ticks: UInt64 = 1_000_000, receipt: Receipt? = nil) {
        let id = descriptor.wireLength(.input, id: nil) == nil ? wire(text).first.flatMap(HIDReportID.init(rawValue:)) : nil
        let packet = wire(text, answering: request, length: descriptor.wireLength(.input, id: id) ?? 0)
        receive(bytes: packet, id: id, timestamp: .ioKit(ticks), timebase: (125, 3), receipt: receipt)
    }
}

// --- [RESULTS]

extension HIDConnection.Event {
    var packet: Data? { if case .report(let report, _, _) = input { Data(report.wireBytes) } else { nil } }
    var notification: HIDPP.Event? { if case .report(_, _, let event) = input { event } else { nil } }
}

extension HIDConnection.Edit {
    var attempt: (prior: Value, requested: Request, writes: [HIDConnection.Write], stopped: DeviceError?, readback: Result<Value, DeviceError>)? {
        switch self {
        case .unchanged: nil
        case .attempted(let prior, let requested, let writes, let stopped, let readback): (prior, requested, writes, stopped, readback)
        }
    }

    @discardableResult func confirmed<Field: HIDConnection.Setting>(_ fields: [Field]..., sourceLocation: SourceLocation = #Testing::sourceLocation) throws -> (prior: Value, now: Value) {
        let (prior, _, writes, stopped, readback) = try #require(attempt, sourceLocation: sourceLocation)
        #expect(stopped == nil, sourceLocation: sourceLocation)
        #expect(writes.map(\.fields) as? [[Field]] == fields, sourceLocation: sourceLocation)
        return (prior, try readback.get())
    }
}
