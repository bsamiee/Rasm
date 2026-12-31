internal import Concurrency
private import Encoding
internal import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDConnection {
    public protocol Notification: Sendable {}

    protocol Session: Sendable {
        static func recognizes(_ descriptor: Descriptor) -> Bool
        init(_ descriptor: Descriptor)
        var restorations: [Deferred<Void, Never>] { get }
        func accepts(_ target: Target) -> Bool
        func authorize(_ request: HIDReport, isExplicit: Bool, on turn: Turn) async throws(DeviceError)
        func replies(to request: HIDReport, at target: Target) throws(DeviceError) -> [Expectation]?
        mutating func receive(_ report: HIDReport, at endpoint: Target) -> Classification
        mutating func admit(_ request: HIDReport, for purpose: Purpose, to target: Target, restoring: Bool) throws(DeviceError)
        mutating func end(_ target: Target?, error: DeviceError?, closing: Bool, at now: ContinuousClock.Instant) -> (@Sendable (HIDConnection) async -> Void)?
        mutating func failure() -> DeviceError?
    }

    struct Classification: Sendable {
        var target: Target?
        var notification: (any Notification)?
        var channel: UInt16?
        var isReply = false
        var expired: Set<Target> = []
    }

    protocol Peripheral: Sendable {
        associatedtype Session: HIDConnection.Session
        init(target: Target, session: Session, connection: HIDConnection)
    }

    static func session(for descriptor: Descriptor) -> (any Session)? {
        let protocols: [any Session.Type] = [HIDPP.Session.self, Keychron.Session.self, Razer.Session.self, SteelSeries.Session.self, Sinowealth.Session.self, GloriousWireless.Session.self]
        return protocols.first { $0.recognizes(descriptor) }?.init(descriptor)
    }

    func recognized<Session: HIDConnection.Session>(_: Session.Type) throws(DeviceError) -> Session {
        try DeviceError.require(state.withLock(\.session) as? Session, or: .unsupportedRoute)
    }

    func peripheral<Device: Peripheral>(_: Device.Type) throws(DeviceError) -> Device {
        Device(target: target, session: try recognized(Device.Session.self), connection: self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDConnection.Session {
    var restorations: [Deferred<Void, Never>] { [] }
    func accepts(_: HIDConnection.Target) -> Bool { false }
    func authorize(_: HIDReport, isExplicit _: Bool, on _: HIDConnection.Turn) {}
    func receive(_: HIDReport, at endpoint: HIDConnection.Target) -> HIDConnection.Classification { .init(target: endpoint) }
    func admit(_: HIDReport, for _: HIDConnection.Purpose, to _: HIDConnection.Target, restoring _: Bool) {}
    func end(_: HIDConnection.Target?, error _: DeviceError?, closing _: Bool, at _: ContinuousClock.Instant) -> (@Sendable (HIDConnection) async -> Void)? { nil }
    func failure() -> DeviceError? { nil }
}

extension HIDConnection.Turn {
    func session<Session: HIDConnection.Session, Value: Sendable>(
        _: Session.Type, for subject: HIDConnection.Target? = nil, _ body: (inout Session) throws(DeviceError) -> Value
    ) throws(DeviceError) -> Value {
        try with(on: subject) { state throws(DeviceError) in
            var session = try DeviceError.require(state.session as? Session, or: .unsupportedRoute)
            defer { state.session = session }
            return try body(&session)
        }
    }
}
