internal import AsyncAlgorithms
internal import Darwin
internal import Dispatch
public import Encoding
internal import MemberwiseInit
internal import notify

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct NotifyStatus: StatusCode {
    public static let errorDomain = "com.apple.notify"

    @Init(label: "_") public let code: UInt32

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

@MemberwiseInit(.public) public struct DarwinNotification: Sendable {
    public protocol State: RawRepresentable<UInt64>, Equatable, Sendable { static var notification: DarwinNotification { get } }

    private final class Registration: Sendable {
        let token: Int32

        init(_ name: String, _ register: (UnsafePointer<CChar>, inout Int32) -> UInt32) throws(HostError) {
            var token = NOTIFY_TOKEN_INVALID
            try unsafe DarwinNotification.call(name) { name in unsafe register(name, &token) }
            self.token = token
        }

        deinit { _ = notify_cancel(token) }
    }

    public let name: String
    @Init(.ignore) private var publishing: Registration? = nil

    private static func call(_ name: String, _ operation: (UnsafePointer<CChar>) -> UInt32) throws(HostError) {
        switch name.utf8.contains(0) ? NOTIFY_STATUS_INVALID_NAME : Int32(bitPattern: name.withCString(operation)) {
        case NOTIFY_STATUS_OK: ()
        case let status: throw .notify(.notification(name), NotifyStatus(UInt32(bitPattern: status)))
        }
    }

    // --- [STATE]

    public var state: UInt64 {
        get throws(HostError) {
            let registration = try registration()
            defer { extendLifetime(registration) }
            var state: UInt64 = 0
            try unsafe Self.call(name) { _ in unsafe notify_get_state(registration.token, &state) }
            return state
        }
    }

    public mutating func set(state: UInt64) throws(HostError) {
        let registration = try registration()
        publishing = registration
        try unsafe Self.call(name) { _ in notify_set_state(registration.token, state) }
        switch try self.state {
        case state: ()
        case let held: throw .readBack(.notification(name), held)
        }
    }

    private func registration() throws(HostError) -> Registration {
        switch publishing {
        case let held?: held
        case nil: try unsafe Registration(name) { name, token in unsafe notify_register_check(name, &token) }
        }
    }

    // --- [DELIVERY]

    public func post() throws(HostError) {
        switch geteuid() {
        case let user where user != 0 && isReserved(from: user): throw .reserved(.notification(name), user)
        default: try unsafe Self.call(name) { name in unsafe notify_post(name) }
        }
    }

    private func isReserved(from user: uid_t) -> Bool {
        let own = "user.uid.\(user)"
        return name.hasPrefix("com.apple.system.") || (name.hasPrefix("user.uid.") && name != own && !name.hasPrefix(own + "."))
    }

    public static func deliveries(of names: Set<String>, bufferingPolicy: AsyncStream<Void>.Continuation.BufferingPolicy = .bufferingNewest(1)) throws(HostError) -> AsyncStream<Void> {
        let (deliveries, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: bufferingPolicy)
        let registrations = try names.sorted().map { name throws(HostError) in
            try unsafe Registration(name) { name, token in unsafe notify_register_dispatch(name, &token, .global()) { _ in continuation.yield() } }
        }
        switch registrations.first {
        case nil: continuation.finish()
        case .some: continuation.onTermination = { _ in extendLifetime(registrations) }
        }
        return deliveries
    }

    public static func readings<Value: Equatable & Sendable>(after names: Set<String>, _ read: @escaping @Sendable () -> Value) throws(HostError) -> some AsyncSequence<Value, Never> & Sendable {
        try deliveries(of: names).readings(read)
    }
}

extension AsyncStream where Element == Void {
    func readings<Value: Equatable & Sendable>(_ read: @escaping @Sendable () -> Value) -> some AsyncSequence<Value, Never> & Sendable {
        chain([()].async, self).map { _ in read() }.removeDuplicates()
    }
}

extension DarwinNotification.State {
    public static var current: Self {
        get throws(HostError) {
            let state = try notification.state
            return switch Self(rawValue: state) {
            case let known?: known
            case nil: throw .unrecognized(.notification(notification.name), String(state))
            }
        }
    }

    public static func changes() throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
        try DarwinNotification.readings(after: [notification.name]) { Result { () throws(HostError) in try current } }
    }
}
