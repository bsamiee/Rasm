package import CasePaths
package import Darwin
import Dispatch
package import Encoding
import Foundation
import notify

// --- [SERVICES] ------------------------------------------------------------------------

package struct DarwinNotification: ~Copyable, Sendable {
    // --- [ERRORS]

    package struct Failure: ModuleError, Equatable {
        package struct Status: Equatable, Sendable, StatusCode {
            package let code: UInt32

            package init(code: UInt32) {
                self.code = code
            }

            package var name: String {
                switch Int32(bitPattern: code) {
                    case NOTIFY_STATUS_INVALID_NAME: "NOTIFY_STATUS_INVALID_NAME"
                    case NOTIFY_STATUS_INVALID_TOKEN: "NOTIFY_STATUS_INVALID_TOKEN"
                    case NOTIFY_STATUS_INVALID_PORT: "NOTIFY_STATUS_INVALID_PORT"
                    case NOTIFY_STATUS_INVALID_FILE: "NOTIFY_STATUS_INVALID_FILE"
                    case NOTIFY_STATUS_INVALID_SIGNAL: "NOTIFY_STATUS_INVALID_SIGNAL"
                    case NOTIFY_STATUS_INVALID_REQUEST: "NOTIFY_STATUS_INVALID_REQUEST"
                    case NOTIFY_STATUS_NOT_AUTHORIZED: "NOTIFY_STATUS_NOT_AUTHORIZED"
                    case NOTIFY_STATUS_OPT_DISABLE: "NOTIFY_STATUS_OPT_DISABLE"
                    case NOTIFY_STATUS_SERVER_NOT_FOUND: "NOTIFY_STATUS_SERVER_NOT_FOUND"
                    case NOTIFY_STATUS_NULL_INPUT: "NOTIFY_STATUS_NULL_INPUT"
                    case NOTIFY_STATUS_FAILED: "NOTIFY_STATUS_FAILED"
                    default: String(code)
                }
            }
        }

        @CasePathable
        package enum Reason: Equatable, Sendable {
            case refused(Status)
            case readBack(UInt64)
            case reserved(uid_t)
        }

        package let subject: String
        package let reason: Reason

        package init(subject: String, reason: Reason) {
            (self.subject, self.reason) = (subject, reason)
        }

        init?(name: String, status: UInt32) {
            guard status != NOTIFY_STATUS_OK else { return nil }
            self.init(subject: name, reason: .refused(Status(code: status)))
        }
    }

    // --- [REGISTRATION]

    package let name: String
    private var token: Int32?

    package init(name: String) {
        self.name = name
    }

    deinit {
        if let token { _ = notify_cancel(token) }
    }

    // --- [STATE]

    package var state: UInt64 {
        get throws(Failure) {
            guard let token else {
                let reading: Int32 = try Self.register(name)
                defer { _ = notify_cancel(reading) }
                return try Self.read(reading, of: name)
            }
            return try Self.read(token, of: name)
        }
    }

    package mutating func set(state: UInt64) throws(Failure) {
        let holding: Int32 =
            switch token {
                case let registered?: registered
                case nil: try Self.register(name)
            }
        token = holding
        if let refused = Failure(name: name, status: notify_set_state(holding, state)) { throw refused }
        let current: UInt64 = try Self.read(holding, of: name)
        guard current == state else { throw Failure(subject: name, reason: .readBack(current)) }
    }

    private static func register(_ name: String) throws(Failure) -> Int32 {
        var token: Int32 = NOTIFY_TOKEN_INVALID
        let status: UInt32 = unsafe notify_register_check(name, &token)
        if let refused = Failure(name: name, status: status) { throw refused }
        return token
    }

    private static func read(_ token: Int32, of name: String) throws(Failure) -> UInt64 {
        var state: UInt64 = 0
        if let refused = Failure(name: name, status: unsafe notify_get_state(token, &state)) { throw refused }
        return state
    }

    // --- [DELIVERY]

    package func post() throws(Failure) {
        let poster: uid_t = geteuid()
        let own = "user.uid.\(poster)"
        let reserved: Bool = name.hasPrefix("com.apple.system.") || (name.hasPrefix("user.uid.") && name != own && !name.hasPrefix(own + "."))
        guard poster == 0 || !reserved else { throw Failure(subject: name, reason: .reserved(poster)) }
        if let refused = Failure(name: name, status: unsafe notify_post(name)) { throw refused }
    }

    package func notifications() throws(Failure) -> AsyncStream<Void> {
        try Self.observe([name])
    }

    package static func observe(_ names: [String]) throws(Failure) -> AsyncStream<Void> {
        let (wakes, delivery) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !names.isEmpty else {
            delivery.finish()
            return wakes
        }
        var seen: Set<String> = []
        var registered: [Int32] = []
        registered.reserveCapacity(names.count)
        for name in names where seen.insert(name).inserted {
            var token: Int32 = NOTIFY_TOKEN_INVALID
            let status: UInt32 = unsafe notify_register_dispatch(name, &token, .global()) { _ in delivery.yield() }
            if let refused = Failure(name: name, status: status) {
                for held in registered { _ = notify_cancel(held) }
                throw refused
            }
            registered.append(token)
        }
        let tokens = registered
        delivery.onTermination = { _ in
            for token in tokens { _ = notify_cancel(token) }
        }
        return wakes
    }
}
