internal import Darwin
public import Dispatch
public import Encoding
internal import Foundation
internal import OrderedCollections
internal import notify

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage(UInt32.self, domain: "com.apple.notify") public struct NotifyStatus: StatusCode {
    public var name: String {
        switch Int32(bitPattern: code) {
        case NOTIFY_STATUS_OK: "ok"
        case NOTIFY_STATUS_INVALID_NAME: "invalid name"
        case NOTIFY_STATUS_INVALID_TOKEN: "invalid token"
        case NOTIFY_STATUS_INVALID_PORT: "invalid port"
        case NOTIFY_STATUS_INVALID_FILE: "invalid file"
        case NOTIFY_STATUS_INVALID_SIGNAL: "invalid signal"
        case NOTIFY_STATUS_INVALID_REQUEST: "invalid request"
        case NOTIFY_STATUS_NOT_AUTHORIZED: "not authorized"
        case NOTIFY_STATUS_OPT_DISABLE: "opt disable"
        case NOTIFY_STATUS_SERVER_NOT_FOUND: "server not found"
        case NOTIFY_STATUS_NULL_INPUT: "null input"
        case NOTIFY_STATUS_FAILED: "failed"
        default: String(code)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct DarwinNotification: ~Copyable, Sendable {
    // --- [REGISTRATION]

    public let name: String
    private var token: Int32?

    public init(name: String) { self.name = name }

    deinit { _ = token.map(notify_cancel) }

    // --- [STATE]

    public var state: UInt64 {
        get throws(NotifyStatus) {
            switch token {
            case let reading?: return try Self.read(reading)
            case nil:
                let reading = try Self.register(name)
                defer { _ = notify_cancel(reading) }
                return try Self.read(reading)
            }
        }
    }

    public mutating func set(state: UInt64) throws(HostError) {
        let name = name
        let current: UInt64 = try HostError.catching(as: { status in .notify(.notification(name), status) }) { () throws(NotifyStatus) in
            let holding: Int32 =
                switch token {
                case let registered?: registered
                case nil: try Self.register(name)
                }
            token = holding
            try Self.check(notify_set_state(holding, state))
            return try Self.read(holding)
        }
        switch current {
        case state: break
        default: throw .init(.readBack(.notification(name), current))
        }
    }

    private static func check(_ status: UInt32) throws(NotifyStatus) {
        switch status {
        case UInt32(NOTIFY_STATUS_OK): break
        default: throw NotifyStatus(status)
        }
    }

    private static func validate(_ name: String) throws(NotifyStatus) {
        switch name.utf8.firstIndex(of: 0) {
        case .some: throw NotifyStatus(UInt32(NOTIFY_STATUS_INVALID_NAME))
        case nil: break
        }
    }

    private static func register(_ name: String) throws(NotifyStatus) -> Int32 {
        try validate(name)
        var token: Int32 = NOTIFY_TOKEN_INVALID
        try check(unsafe notify_register_check(name, &token))
        return token
    }

    private static func read(_ token: Int32) throws(NotifyStatus) -> UInt64 {
        var state: UInt64 = 0
        try check(unsafe notify_get_state(token, &state))
        return state
    }

    // --- [DELIVERY]

    public func post() throws(HostError) {
        try Self.validatePostPermission(name: name, euid: geteuid())
        try HostError.catching(as: { status in .notify(.notification(name), status) }) { () throws(NotifyStatus) in
            try Self.validate(name)
            try Self.check(unsafe notify_post(name))
        }
    }

    static func validatePostPermission(name: String, euid: uid_t) throws(HostError) {
        let own = "user.uid.\(euid)"
        let reserved: Bool = name.hasPrefix("com.apple.system.") || (name.hasPrefix("user.uid.") && name != own && !name.hasPrefix(own + "."))
        switch euid {
        case 0: break
        case _ where reserved: throw .init(.reserved(.notification(name), euid))
        default: break
        }
    }

    public func notifications(queue: DispatchQueue = .global(), bufferingPolicy: AsyncStream<Void>.Continuation.BufferingPolicy = .bufferingNewest(1)) throws(NotifyStatus) -> AsyncStream<Void> {
        try Self.observe([name], queue: queue, bufferingPolicy: bufferingPolicy)
    }

    public static func observe(
        _ names: some Sequence<String>, queue: DispatchQueue = .global(), bufferingPolicy: AsyncStream<Void>.Continuation.BufferingPolicy = .bufferingNewest(1)
    ) throws(NotifyStatus) -> AsyncStream<Void> {
        let (wakes, delivery) = AsyncStream<Void>.makeStream(bufferingPolicy: bufferingPolicy)
        let uniqueNames = OrderedSet(names)
        switch uniqueNames.count {
        case 0: delivery.finish()
        default:
            let registrations = try uniqueNames.map { name throws(NotifyStatus) in try Subscription(name: name, queue: queue, delivery: delivery) }
            delivery.onTermination = { _ in withExtendedLifetime(registrations) {} }
        }
        return wakes
    }

    private final class Subscription: Sendable {
        private let token: Int32

        init(name: String, queue: DispatchQueue, delivery: AsyncStream<Void>.Continuation) throws(NotifyStatus) {
            try DarwinNotification.validate(name)
            var registered: Int32 = NOTIFY_TOKEN_INVALID
            try DarwinNotification.check(unsafe notify_register_dispatch(name, &registered, queue) { _ in delivery.yield() })
            token = registered
        }

        deinit { _ = notify_cancel(token) }
    }
}
