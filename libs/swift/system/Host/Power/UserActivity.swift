internal import Encoding
internal import Foundation
internal import IOKit.pwr_mgt

// --- [TYPES] ---------------------------------------------------------------------------

public struct UserActivity: ~Copyable, Sendable {
    public enum Presence: UInt64, DarwinNotification.State {
        case idle
        case active

        public static let notification = DarwinNotification(name: "com.apple.system.powermanagement.useractivity")
    }

    private let declare: @Sendable (inout IOPMAssertionID) -> IOReturn
    private var assertion: PowerAssertion

    init(
        reason: String, declare: @escaping @Sendable (inout IOPMAssertionID) -> IOReturn, releaseID: @escaping @Sendable (IOPMAssertionID) -> IOReturn
    ) throws(HostError) {
        try HostError.require(reason.count <= 128, .outOfRange(.sleepAssertion(reason), Double(reason.count)))
        var assertion = PowerAssertion(reason: reason, releaseID: releaseID)
        try assertion.acquire(declare)
        self.declare = declare
        self.assertion = assertion
    }

    public init(reason: String, remote: Bool = false) throws(HostError) {
        try self.init(
            reason: reason, declare: { id in unsafe IOPMAssertionDeclareUserActivity(reason as CFString, remote ? kIOPMUserActiveRemote : kIOPMUserActiveLocal, &id) },
            releaseID: { id in IOPMAssertionRelease(id) })
    }

    public mutating func renew() throws(HostError) { try assertion.acquire(declare) }

    public consuming func release() throws(HostError) { try assertion.release() }
}
