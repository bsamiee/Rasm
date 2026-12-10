import Darwin
import Dispatch
package import Errors
import Foundation
import notify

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
        get throws(NotifyStatus) {
            guard let token else {
                let reading: Int32 = try Self.register(name)
                defer { _ = notify_cancel(reading) }
                return try Self.read(reading)
            }
            return try Self.read(token)
        }
    }

    package mutating func set(state: UInt64) throws(HostError) {
        let holding: Int32 =
            switch token {
                case let registered?: registered
                case nil:
                    try Result { () throws(NotifyStatus) in try Self.register(name) }
                        .mapError { status in HostError(subject: name, reason: .notify(status)) }
                        .get()
            }
        token = holding
        try Self.check(name, status: notify_set_state(holding, state))
        let current: UInt64 =
            try Result { () throws(NotifyStatus) in try Self.read(holding) }
            .mapError { status in HostError(subject: name, reason: .notify(status)) }
            .get()
        guard current == state else { throw HostError(subject: name, reason: .readBack(current)) }
    }

    private static func check(_ status: UInt32) throws(NotifyStatus) {
        guard status == NOTIFY_STATUS_OK else { throw NotifyStatus(status) }
    }

    private static func check(_ name: String, status: UInt32) throws(HostError) {
        guard status == NOTIFY_STATUS_OK else { throw HostError(subject: name, reason: .notify(NotifyStatus(status))) }
    }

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

    package func post() throws(HostError) {
        try Self.validatePostPermission(name: name, euid: geteuid())
        try Self.check(name, status: unsafe notify_post(name))
    }

    static func validatePostPermission(name: String, euid: uid_t) throws(HostError) {
        let own = "user.uid.\(euid)"
        let reserved: Bool = name.hasPrefix("com.apple.system.") || (name.hasPrefix("user.uid.") && name != own && !name.hasPrefix(own + "."))
        guard euid == 0 || !reserved else { throw HostError(subject: name, reason: .reserved(euid)) }
    }

    package func notifications() throws(NotifyStatus) -> AsyncStream<Void> {
        try Self.observe([name])
    }

    package static func observe(_ names: [String]) throws(NotifyStatus) -> AsyncStream<Void> {
        let (wakes, delivery) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !names.isEmpty else {
            delivery.finish()
            return wakes
        }
        var seen: Set<String> = []
        let uniqueNames = names.filter { name in seen.insert(name).inserted }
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
        delivery.onTermination = { _ in
            for token in tokens { _ = notify_cancel(token) }
        }
        return wakes
    }
}
