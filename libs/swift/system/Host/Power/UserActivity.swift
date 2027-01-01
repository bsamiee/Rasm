internal import CoreFoundation
internal import Encoding
internal import IOKit.pwr_mgt

// --- [TYPES] ---------------------------------------------------------------------------

public struct UserActivity: ~Copyable, Sendable {
    public enum Kind: Hashable, Sendable {
        case local
        case remote
        case networkClient
    }

    public enum Presence: UInt64, DarwinNotification.State {
        case idle
        case active

        public static let notification = DarwinNotification(name: "com.apple.system.powermanagement.useractivity")
    }

    private let declare: @Sendable (inout IOPMAssertionID) -> IOReturn
    private var assertion: PowerAssertion

    public init(reason: String, kind: Kind = .local) throws(HostError) {
        func user(_ type: IOPMUserActiveType) -> @Sendable (inout IOPMAssertionID) -> IOReturn { { id in unsafe IOPMAssertionDeclareUserActivity(reason as CFString, type, &id) } }
        let declare: @Sendable (inout IOPMAssertionID) -> IOReturn =
            switch kind {
            case .local: user(kIOPMUserActiveLocal)
            case .remote: user(kIOPMUserActiveRemote)
            case .networkClient: { id in unsafe IOPMDeclareNetworkClientActivity(reason as CFString, &id) }
            }
        try self.init(reason: reason, kind: kind, declare: declare, releaseID: IOPMAssertionRelease)
    }

    init(reason: String, kind: Kind = .local, declare: @escaping @Sendable (inout IOPMAssertionID) -> IOReturn, releaseID: @escaping @Sendable (IOPMAssertionID) -> IOReturn) throws(HostError) {
        let query = HostQuery.sleepAssertion(reason)
        let (count, limit) = (reason.count, 128)
        try HostError.require(kind == .networkClient ? count < limit : count <= limit, .outOfRange(query, Double(count)))
        let id = try query.assertionID(declare)
        self.declare = declare
        assertion = PowerAssertion(query: query, id: id, releaseID: releaseID)
    }

    public mutating func renew() throws(HostError) { assertion.id = try assertion.query.assertionID(renewing: assertion.id, declare) }
    public consuming func release() throws(HostError) { try assertion.release() }
}
