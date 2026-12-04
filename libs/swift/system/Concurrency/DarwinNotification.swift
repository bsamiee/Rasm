package import CasePaths
import Dispatch
package import Encoding
import Foundation
import notify

// --- [ERRORS] --------------------------------------------------------------------------

package struct DarwinNotificationFailure: ModuleError, Equatable {
    package struct Status: Equatable, Sendable, StatusCode {
        package let code: UInt32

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
    }

    package let subject: String
    package let reason: Reason
}

extension DarwinNotificationFailure {
    init?(name: String, status: UInt32) {
        guard status != NOTIFY_STATUS_OK else { return nil }
        self.init(subject: name, reason: .refused(Status(code: status)))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct DarwinNotification: ~Copyable, Sendable {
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
        get throws(DarwinNotificationFailure) {
            guard let token else {
                let reading: Int32 = try Self.register(name)
                defer { _ = notify_cancel(reading) }
                return try Self.read(reading, of: name).get()
            }
            return try Self.read(token, of: name).get()
        }
    }

    package mutating func set(state: UInt64) throws(DarwinNotificationFailure) {
        let holding: Int32 =
            switch token {
                case let registered?: registered
                case nil: try Self.register(name)
            }
        token = holding
        if let refused = DarwinNotificationFailure(name: name, status: notify_set_state(holding, state)) { throw refused }
        let current: UInt64 = try Self.read(holding, of: name).get()
        guard current == state else { throw DarwinNotificationFailure(subject: name, reason: .readBack(current)) }
    }

    private static func register(_ name: String) throws(DarwinNotificationFailure) -> Int32 {
        var token: Int32 = NOTIFY_TOKEN_INVALID
        let status: UInt32 = unsafe notify_register_check(name, &token)
        if let refused = DarwinNotificationFailure(name: name, status: status) { throw refused }
        return token
    }

    private static func read(_ token: Int32, of name: String) -> Result<UInt64, DarwinNotificationFailure> {
        var state: UInt64 = 0
        let status: UInt32 = unsafe notify_get_state(token, &state)
        return switch DarwinNotificationFailure(name: name, status: status) {
            case let refused?: .failure(refused)
            case nil: .success(state)
        }
    }

    // --- [DELIVERY]

    package func post() throws(DarwinNotificationFailure) {
        let status: UInt32 = unsafe notify_post(name)
        if let refused = DarwinNotificationFailure(name: name, status: status) { throw refused }
    }

    package func notifications() -> some AsyncSequence<Result<UInt64, DarwinNotificationFailure>, Never> & Sendable {
        let name: String = self.name
        let queue = DispatchSerialQueue(label: name)
        let (states, delivery) = AsyncStream<Result<UInt64, DarwinNotificationFailure>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var token: Int32 = NOTIFY_TOKEN_INVALID
        let status: UInt32 = unsafe notify_register_dispatch(name, &token, queue) { (delivered: Int32) in delivery.yield(Self.read(delivered, of: name)) }
        let registered: Int32 = token
        switch DarwinNotificationFailure(name: name, status: status) {
            case let refused?:
                delivery.yield(.failure(refused))
                delivery.finish()
            case nil:
                delivery.onTermination = { _ in _ = notify_cancel(registered) }
                queue.async { delivery.yield(Self.read(registered, of: name)) }
        }
        return states
    }
}
