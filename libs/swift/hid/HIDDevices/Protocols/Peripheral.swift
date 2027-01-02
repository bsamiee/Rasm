private import Algorithms
private import Encoding
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    protocol Session: Sendable {
        static func open(_ descriptor: Descriptor) -> Self?

        var targets: Set<Target> { get }
        func accepts(_ target: Target) -> Bool
        func authorize(_ request: HIDReport, isExplicit: Bool, on transaction: Transaction) async throws(DeviceError)
        func replies(to request: HIDReport, at target: Target) throws(DeviceError) -> [Expectation]?
        mutating func receive(_ report: HIDReport, at endpoint: Target) -> Classification
    }

    protocol Peripheral: Sendable {
        var target: Target { get }
        var connection: HIDConnection { get }
    }

    struct Classification: Sendable {
        var target: Target?
        var notification: HIDPP.Event?
        var channel: UInt16?
        var isReply = false
        var expired: Set<Target> = []
    }
}

extension HIDConnection.Session {
    var targets: Set<HIDConnection.Target> { [] }
    func accepts(_ target: HIDConnection.Target) -> Bool { targets.contains(target) }
    func authorize(_: HIDReport, isExplicit _: Bool, on _: HIDConnection.Transaction) {}
    func receive(_: HIDReport, at endpoint: HIDConnection.Target) -> HIDConnection.Classification { .init(target: endpoint) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection {
    private static let protocols: [any Session.Type] = [HIDPP.Session.self, Keychron.Session.self, Razer.Session.self, SteelSeries.Session.self, Sinowealth.Session.self, GloriousWireless.Session.self]

    static func session(for descriptor: Descriptor) -> (any Session)? { protocols.firstNonNil { $0.open(descriptor) } }

    func recognized<Model: Session>(_: Model.Type) throws(DeviceError) -> (target: Target, session: Model, descriptor: Descriptor) {
        try state.withLock { state throws(DeviceError) in (state.endpoint, try DeviceError.require(state.session as? Model, or: .unsupportedRoute), state.descriptor) }
    }
}

extension HIDDiscovery.ReportCollection {
    func matches(_ descriptor: HIDConnection.Descriptor) -> Bool {
        vendorID == descriptor.vendorID && (productID == nil || productID == descriptor.productID) && usage.map(descriptor.supports) != false
    }
}

extension HIDConnection.Peripheral {
    func transaction<Value: Sendable>(until deadline: ContinuousClock.Instant, _ operation: @Sendable (HIDConnection.Transaction) async throws(DeviceError) -> Value) async throws(DeviceError) -> Value
    { try await connection.transaction(to: target, until: deadline, operation) }
}

extension HIDConnection.Transaction {
    func session<Model: HIDConnection.Session, Value: Sendable>(
        _: Model.Type, for subject: HIDConnection.Target? = nil, _ body: (inout Model) throws(DeviceError) -> Value
    ) throws(DeviceError) -> Value {
        try with(on: subject) { state throws(DeviceError) in
            var session = try DeviceError.require(state.session as? Model, or: .unsupportedRoute)
            defer { state.session = session }
            return try body(&session)
        }
    }
}
