internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

let sourceRatio = HIDConnection.Event.Timestamp.Timebase(numerator: 125, denominator: 3)
let deadline = ContinuousClock().systemEpoch + .seconds(60)
let singleReport = HIDConnection.Selection(capacity: 1, reportIDs: [HIDReportID.allReports])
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
    var bytes = Data(capacity: length)
    text.split(separator: " ").forEach { token in
        switch (token.first, token.last) {
        case ("@", _): bytes.count = Int(token.dropFirst()) ?? bytes.count
        case ("n", _): bytes.append(nonce)
        case (_, "t"): bytes.append((UInt8(token.prefix(1), radix: 16) ?? 0) << 4 | tag)
        default: bytes.append(UInt8(token, radix: 16) ?? 0)
        }
    }
    bytes.count = max(bytes.count, length)
    return bytes
}

func report(_ text: String, _ type: HIDReportType = .input) -> HIDReport {
    let bytes = wire(text)
    return HIDReport(type: type, id: HIDReportID(rawValue: bytes[0]), payload: bytes.dropFirst())
}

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
    return HIDConnection.Descriptor(bytes: Data(collection + fields + [0xC0]), .init(vendorID: vendorID, productID: productID, usbInterfaceNumber: interface, transport: .usb, serialNumber: serial))
}

extension HIDConnection.Client {
    static func supplied(
        _ descriptor: HIDConnection.Descriptor = .init(bytes: keyboardDescriptor), elements: [HIDConnection.Element] = [], transport: HIDConnection.Transport = .updating(),
        close: @escaping @Sendable () async throws(DeviceError) -> Void = {}
    ) -> Self {
        Self(
            descriptor: descriptor, elements: elements, transport: transport, seize: { admit throws(DeviceError) in try admit() }, monitor: { _, admit throws(DeviceError) in try admit() },
            close: close)
    }
}

extension HIDConnection.Transport {
    static func updating(_ update: @escaping @Sendable (HIDConnection.Update, Duration) async throws(DeviceError) -> HIDConnection.Outcome = { _, _ in .missing }) -> Self {
        Self(
            send: { _, _ throws(DeviceError) in throw .unsupportedReport }, report: { _, _, _ throws(DeviceError) in throw .unsupportedReport },
            update: { step, admit async throws(DeviceError) in try await update(step, admit()) })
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
    let registry = HIDDiscovery.Registry()
    let clock: HeldClock
    private let sleeps: AsyncStream<Call<Duration, Void>>

    init(elapsing delays: Set<Duration> = [.microseconds(600), .milliseconds(50)]) {
        let (sleeps, pause) = Call<Duration, Void>.held()
        self.sleeps = sleeps
        clock = HeldClock { duration in
            let wait = delays.contains(duration) ? nil : pause
            try await wait?(duration)
        }
    }

    @discardableResult func elapsing<Value>(_ delay: Duration, _ body: () async throws -> Value) async rethrows -> Value {
        async let _: Void = sleeps.filter { call in call.input == delay }.forEach { call in call.answer() }
        return try await body()
    }

    func delaying(_ exchange: Exchange, by delay: Duration, until limit: ContinuousClock.Instant = deadline) -> (Exchange, Duration) {
        (exchange.then { _, _ in clock.advance(by: delay) }, clock.now.duration(to: limit) - delay)
    }

    func reached(_ delay: Duration, when waiting: @Sendable () -> Bool = { true }) async throws { _ = try #require(await sleeps.first { call in call.input == delay && waiting() }) }

    func discovery(onCancel: @escaping @Sendable () -> Void = {}) -> HIDDiscovery { HIDDiscovery(registry: registry, clock: clock, cancel: onCancel) }

    @discardableResult func open<Value: Sendable>(
        _ descriptor: HIDConnection.Descriptor = .init(bytes: keyboardDescriptor), id: UInt64 = 41, object: UInt64? = 101, elements: [HIDConnection.Element] = [],
        observing selection: HIDConnection.Selection? = nil, responseDelay: Duration? = nil, transport: @escaping @Sendable (HIDConnection) -> HIDConnection.Transport = { _ in .updating() },
        _ body: @Sendable (HIDConnection) async throws -> Value
    ) async throws -> Value {
        let devices = discovery()
        defer { devices.cancel() }
        let attachment = try devices.attach(id, object: object, responseDelay: responseDelay) { connection in .supplied(descriptor, elements: elements, transport: transport(connection)) }
        return try await devices.open(attachment, observing: selection, body)
    }
}

extension HIDDiscovery {
    @discardableResult func attach(
        _ id: UInt64 = 41, object: UInt64? = nil, responseDelay: Duration? = nil, open: @escaping @Sendable (HIDConnection) async throws(DeviceError) -> HIDConnection.Client = { _ in .supplied() }
    ) throws -> Attachment { try #require(watch.match(.reportCollection(.init(vendorID: 0x1234, productID: 0x5678, responseDelay: responseDelay)), deviceID: id, object: object, open: open)) }

    @discardableResult func open<Value: Sendable>(
        _ attachment: Attachment, observing selection: HIDConnection.Selection? = nil, until limit: ContinuousClock.Instant = deadline, _ body: @Sendable (HIDConnection) async throws -> Value
    ) async throws -> Value {
        @Sendable func classified(_ connection: HIDConnection) async throws(DeviceError) -> Value { do { return try await body(connection) } catch { throw DeviceError(classifying: error) } }
        do throws(DeviceError) {
            switch selection {
            case nil: return try await withConnection(to: attachment, until: limit, classified)
            case let selection?:
                return try await withConnection(to: attachment, access: .observing { _, _ in (selection, ()) }, until: limit) { connection, _ async throws(DeviceError) in
                    try await classified(connection)
                }
            }
        } catch .underlying(let failure) { throw failure }
    }
}

// --- [CONVERSATIONS]

struct Exchange: ExpressibleByStringInterpolation, Sendable {
    fileprivate enum Request: Equatable, Sendable {
        case send(HIDReportType, Data)
        case get(HIDReportType, HIDReportID?)
    }

    fileprivate let request: @Sendable (Data, Int) -> Request
    fileprivate let replies: [String]
    fileprivate var padded = true
    fileprivate var perform: @Sendable (HIDConnection, Data) async throws(DeviceError) -> Void = { _, _ in }

    init(stringLiteral text: String) {
        let sides = text.components(separatedBy: " > ")
        let bytes = sides[0]
        request = { sent, length in .send(.output, wire(bytes, answering: sent, length: length)) }
        replies = sides.dropFirst().flatMap { $0.components(separatedBy: " | ") }
    }

    init(setting bytes: String, notices: String? = nil) {
        request = { sent, length in .send(.feature, wire(bytes, answering: sent, length: length)) }
        replies = notices?.components(separatedBy: " | ") ?? []
    }

    init(reading id: UInt8? = nil, reply: String, padded: Bool = true) {
        request = { _, _ in .get(.feature, id.flatMap(HIDReportID.init(rawValue:))) }
        replies = [reply]
        self.padded = padded
    }

    func then(_ perform: @escaping @Sendable (HIDConnection, _ request: Data) async throws(DeviceError) -> Void) -> Self {
        var exchange = self
        exchange.perform = perform
        return exchange
    }

    func failing(with error: DeviceError) -> Self { then { _, _ throws(DeviceError) in throw error } }
}

final class Conversation: Sendable {
    let fixture: DeviceFixture
    private let descriptor: HIDConnection.Descriptor
    private let script: [Exchange]
    private let admitting: @Sendable (HIDConnection, HIDReport) async -> Void
    private let log = Mutex<[(sent: Exchange.Request, expected: Exchange.Request?, budget: Duration)]>([])

    init(
        with descriptor: HIDConnection.Descriptor, _ script: [Exchange]..., on fixture: DeviceFixture = DeviceFixture(),
        admitting: @escaping @Sendable (HIDConnection, HIDReport) async -> Void = { _, _ in }
    ) { (self.descriptor, self.script, self.fixture, self.admitting) = (descriptor, Array(script.joined()), fixture, admitting) }

    var budgets: [Duration] { log.withLock(\.self).map(\.budget) }
    var count: Int { log.withLock(\.count) }

    @discardableResult func open<Value: Sendable>(
        observing selection: HIDConnection.Selection? = nil, id: UInt64 = 41, object: UInt64? = 101, responseDelay: Duration? = nil, _ body: @Sendable (HIDConnection) async throws -> Value
    ) async throws -> Value {
        defer {
            let transfers = log.withLock(\.self)
            let pending = script.dropFirst(transfers.count).map { $0.request(Data(), 0) }
            expectNoDifference(transfers.map(\.sent), transfers.compactMap(\.expected) + pending)
        }
        return try await fixture.open(descriptor, id: id, object: object, observing: selection, responseDelay: responseDelay, transport: transport, body)
    }

    @discardableResult func mouse<Value: Sendable>(observing selection: HIDConnection.Selection? = nil, _ body: @Sendable (HIDPP.Device) async throws -> Value) async throws -> Value {
        try await open(observing: selection) { connection in
            switch try await connection.hidpp(until: deadline) {
            case .direct(let mouse): try await body(mouse)
            case .receiver: throw DeviceError.unsupportedRoute
            }
        }
    }

    @discardableResult func receiver<Value: Sendable>(observing selection: HIDConnection.Selection? = nil, _ body: @Sendable (HIDPP.Receiver) async throws -> Value) async throws -> Value {
        try await open(observing: selection) { connection in
            switch try await connection.hidpp(until: deadline) {
            case .receiver(let receiver): try await body(receiver)
            case .direct: throw DeviceError.unsupportedRoute
            }
        }
    }

    private func take(_ sent: Exchange.Request, length: Int = 0, within budget: Duration) throws(DeviceError) -> Exchange {
        let bytes = if case .send(_, let request) = sent { request } else { Data() }
        let exchange = log.withLock { log -> Exchange? in
            let next = script.dropFirst(log.count).first
            let expected = next?.request(bytes, length)
            log.append((sent, expected, budget))
            return sent == expected ? next : nil
        }
        return try DeviceError.require(exchange, or: .unsupportedReport)
    }

    @Sendable private func transport(_ connection: HIDConnection) -> HIDConnection.Transport {
        HIDConnection.Transport(
            send: { [self] report, admit async throws(DeviceError) in
                await admitting(connection, report)
                let (budget, request, length) = (try admit(), report.wireBytes, descriptor.wireLength(report.type, id: report.id) ?? 0)
                let exchange = try take(.send(report.type, request), length: length, within: budget)
                exchange.replies.forEach { reply in connection.deliver(reply, answering: request) }
                try await exchange.perform(connection, request)
            },
            report: { [self] type, id, admit async throws(DeviceError) in
                let exchange = try take(.get(type, id), within: admit())
                try await exchange.perform(connection, Data())
                return wire(exchange.replies.first ?? "", length: exchange.padded ? descriptor.wireLength(type, id: id) ?? 0 : 0)
            }, update: { _, _ in .missing })
    }
}

extension HIDConnection {
    func deliver(_ text: String, answering request: Data = Data(), ticks: UInt64 = 1_000_000, receipt: Receipt? = nil) {
        var packet = wire(text, answering: request)
        let id = descriptor.wireLength(.input, id: nil) == nil ? packet.first.flatMap(HIDReportID.init(rawValue:)) : nil
        packet.count = max(packet.count, descriptor.wireLength(.input, id: id) ?? 0)
        receive(bytes: packet, id: id, timestamp: .ioKit(ticks, sourceRatio), receipt: receipt)
    }
}

// --- [RESULTS]

extension AsyncIteratorProtocol where Element: Sendable {
    mutating func expectEnd(throwing expected: DeviceError, sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
        do {
            _ = try await next(isolation: #isolation)
            Issue.record("Expected \(expected)", sourceLocation: sourceLocation)
        } catch let error as DeviceError { #expect(error == expected, sourceLocation: sourceLocation) }
        let end = try await next(isolation: #isolation)
        #expect(end == nil, sourceLocation: sourceLocation)
    }
}

extension HIDConnection.Event { var packet: Data? { if case .report(let report, _, _) = input { report.wireBytes } else { nil } } }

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
