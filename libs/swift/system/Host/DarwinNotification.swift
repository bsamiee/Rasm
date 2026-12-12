internal import Darwin
internal import Dispatch
public import Errors
internal import OrderedCollections
internal import notify

// --- [ERRORS] --------------------------------------------------------------------------

public struct NotifyStatus: StatusCode {
    public let code: UInt32

    public init(_ code: UInt32) { self.code = code }

    public static var errorDomain: String { "com.apple.notify" }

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

package struct DarwinNotification: ~Copyable, Sendable {
    // --- [REGISTRATION]

    package let name: String
    private var token: Int32?

    package init(name: String) { self.name = name }

    deinit { if let token { _ = notify_cancel(token) } }

    // --- [STATE]

    package var state: UInt64 {
        get throws(NotifyStatus) {
            guard let token else {
                let reading: Int32 = try Self.register(name)
                defer { _ = notify_cancel(reading) }
                return try Self.read(reading)
            }
            return try Self.read(token)
        }
    }

    package mutating func set(state: UInt64) throws(DomainError<HostReason>) {
        let name = name
        let current: UInt64 = try DomainError<HostReason>.catching(subject: name, as: HostReason.notify) { () throws(NotifyStatus) in
            let holding: Int32 =
                switch token {
                case let registered?: registered
                case nil: try Self.register(name)
                }
            token = holding
            try Self.check(notify_set_state(holding, state))
            return try Self.read(holding)
        }
        guard current == state else { throw .init(subject: name, reason: .readBack(current)) }
    }

    private static func check(_ status: UInt32) throws(NotifyStatus) { guard status == NOTIFY_STATUS_OK else { throw NotifyStatus(status) } }

    private static func register(_ name: String) throws(NotifyStatus) -> Int32 {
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

    package func post() throws(DomainError<HostReason>) {
        try Self.validatePostPermission(name: name, euid: geteuid())
        try DomainError<HostReason>.catching(subject: name, as: HostReason.notify) { () throws(NotifyStatus) in try Self.check(unsafe notify_post(name)) }
    }

    static func validatePostPermission(name: String, euid: uid_t) throws(DomainError<HostReason>) {
        let own = "user.uid.\(euid)"
        let reserved: Bool = name.hasPrefix("com.apple.system.") || (name.hasPrefix("user.uid.") && name != own && !name.hasPrefix(own + "."))
        guard euid == 0 || !reserved else { throw .init(subject: name, reason: .reserved(euid)) }
    }

    package func notifications() throws(NotifyStatus) -> AsyncStream<Void> { try Self.observe([name]) }

    package static func observe(_ names: [String]) throws(NotifyStatus) -> AsyncStream<Void> {
        let (wakes, delivery) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !names.isEmpty else {
            delivery.finish()
            return wakes
        }
        let uniqueNames = OrderedSet(names)
        var registered: [Int32] = []
        registered.reserveCapacity(uniqueNames.count)
        do throws(NotifyStatus) {
            for name in uniqueNames {
                var token: Int32 = NOTIFY_TOKEN_INVALID
                try check(unsafe notify_register_dispatch(name, &token, .global()) { _ in delivery.yield() })
                registered.append(token)
            }
        } catch {
            for held in registered { _ = notify_cancel(held) }
            throw error
        }
        let tokens = registered
        delivery.onTermination = { _ in for token in tokens { _ = notify_cancel(token) } }
        return wakes
    }
}
