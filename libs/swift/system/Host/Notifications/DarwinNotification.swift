internal import Concurrency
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

    public struct Publisher: ~Copyable, Sendable {
        fileprivate let token: Token

        public func set(state: UInt64) throws(HostError) {
            try token.publish(state)
            let held = try token.state()
            try HostError.require(held == state, .readBack(.notification(token.notification.name), held))
        }
    }

    struct Calls: Sendable {
        var user: @Sendable () -> uid_t = { geteuid() }
        var check: @Sendable (String, inout Int32) -> UInt32 = { name, token in unsafe notify_register_check(name, &token) }

        var dispatch: @Sendable (String, inout Int32, @escaping @Sendable () -> Void) -> UInt32 = { name, token, deliver in unsafe notify_register_dispatch(name, &token, .global()) { _ in deliver() }
        }

        var state: @Sendable (Int32, inout UInt64) -> UInt32 = { token, state in unsafe notify_get_state(token, &state) }
        var publish: @Sendable (Int32, UInt64) -> UInt32 = { token, state in notify_set_state(token, state) }
        var post: @Sendable (String) -> UInt32 = { name in unsafe notify_post(name) }
        var cancel: @Sendable (Int32) -> UInt32 = { token in notify_cancel(token) }
    }

    fileprivate final class Token: Sendable {
        fileprivate let notification: DarwinNotification
        private let id: Int32

        init(_ notification: DarwinNotification, _ register: (String, inout Int32) -> UInt32) throws(HostError) {
            var id = NOTIFY_TOKEN_INVALID
            try notification.check(register(notification.validName, &id))
            (self.notification, self.id) = (notification, id)
        }

        deinit { _ = notification.calls.cancel(id) }

        func state() throws(HostError) -> UInt64 {
            var state: UInt64 = 0
            try notification.check(notification.calls.state(id, &state))
            return state
        }

        func publish(_ state: UInt64) throws(HostError) { try notification.check(notification.calls.publish(id, state)) }
    }

    public let name: String
    @Init(.ignore) var calls = Calls()

    fileprivate var registered: Token { get throws(HostError) { try Token(self, calls.check) } }

    public var state: UInt64 { get throws(HostError) { try registered.state() } }

    public func publisher() throws(HostError) -> Publisher { try Publisher(token: registered) }

    public func post() throws(HostError) {
        let user = calls.user()
        try HostError.require(user == 0 || !isReserved(from: user), .reserved(.notification(name), user))
        try check(calls.post(validName))
    }

    public static func deliveries(of names: Set<String>, bufferingPolicy: AsyncStream<Void>.Continuation.BufferingPolicy = .bufferingNewest(1)) throws(HostError) -> AsyncStream<Void> {
        try deliveries(of: names, bufferingPolicy: bufferingPolicy, through: Calls())
    }

    public static func readings<Value: Equatable & Sendable>(after names: Set<String>, _ read: @escaping @Sendable () -> Value) throws(HostError) -> some AsyncSequence<Value, Never> & Sendable {
        try deliveries(of: names).readings(read)
    }

    static func deliveries(of names: Set<String>, bufferingPolicy: AsyncStream<Void>.Continuation.BufferingPolicy, through calls: Calls) throws(HostError) -> AsyncStream<Void> {
        try AsyncStream(
            bufferingPolicy: bufferingPolicy,
            observing: { continuation throws(HostError) in
                try names.sorted().map { name throws(HostError) -> Token in
                    var notification = DarwinNotification(name: name)
                    notification.calls = calls
                    return try notification.observe { continuation.yield() }
                }
            })
    }

    private var validName: String {
        get throws(HostError) {
            try HostError.require(!name.utf8.contains(0), .notify(.notification(name), NotifyStatus(UInt32(NOTIFY_STATUS_INVALID_NAME))))
            return name
        }
    }

    private func check(_ status: UInt32) throws(HostError) { try HostError.require(status == UInt32(NOTIFY_STATUS_OK), .notify(.notification(name), NotifyStatus(status))) }

    fileprivate func observe(_ deliver: @escaping @Sendable () -> Void) throws(HostError) -> Token { try Token(self) { name, id in calls.dispatch(name, &id, deliver) } }

    private func isReserved(from user: uid_t) -> Bool {
        let own = "user.uid.\(user)"
        return name.hasPrefix("com.apple.system.") || (name.hasPrefix("user.uid.") && name != own && !name.hasPrefix(own + "."))
    }
}

extension DarwinNotification.State {
    public init?(rawValue: UInt64) where Self: CaseIterable {
        switch Self.allCases.first(where: { $0.rawValue == rawValue }) {
        case let value?: self = value
        case nil: return nil
        }
    }

    private init(reading token: DarwinNotification.Token) throws(HostError) {
        let state = try token.state()
        self = try HostError.require(Self(rawValue: state), or: .unrecognized(.notification(token.notification.name), String(state)))
    }

    public static var current: Self { get throws(HostError) { try Self(reading: notification.registered) } }

    public static func changes() throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable { try changes(of: notification) }

    static func changes(of notification: DarwinNotification) throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = try notification.observe { wake.yield() }
        wake.onTermination = { _ in extendLifetime(token) }
        return wakes.readings { [weak token] in Result { () throws(HostError) in try Self(reading: HostError.require(token, or: .cancelled)) } }
    }
}
