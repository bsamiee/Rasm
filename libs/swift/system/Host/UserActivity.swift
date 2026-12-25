internal import Foundation
internal import IOKit.pwr_mgt

// --- [TYPES] ---------------------------------------------------------------------------

public struct UserActivity: ~Copyable, Sendable {
    public enum Presence: UInt64, DarwinNotification.State {
        case idle
        case active

        public static let notification = DarwinNotification(name: "com.apple.system.powermanagement.useractivity")
    }

    private let reason: String
    private let declare: @Sendable (inout IOPMAssertionID) -> IOReturn
    private let release: @Sendable (IOPMAssertionID) -> Void
    private var id = IOPMAssertionID(kIOPMNullAssertionID)

    init(reason: String, declare: @escaping @Sendable (inout IOPMAssertionID) -> IOReturn, release: @escaping @Sendable (IOPMAssertionID) -> Void) throws(HostError) {
        (self.reason, self.declare, self.release) = (reason, declare, release)
        try renew()
    }

    public init(reason: String, remote: Bool = false) throws(HostError) {
        try self.init(
            reason: reason, declare: { id in unsafe IOPMAssertionDeclareUserActivity(reason as CFString, remote ? kIOPMUserActiveRemote : kIOPMUserActiveLocal, &id) },
            release: { id in _ = IOPMAssertionRelease(id) })
    }

    deinit { release(id) }

    public mutating func renew() throws(HostError) { try HostQuery.assertion(reason).check(declare(&id)) }
}
