internal import Encoding
public import Foundation
internal import IOKit.pwr_mgt
internal import MemberwiseInit
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

struct PowerAssertion: ~Copyable, Sendable {
    let query: HostQuery
    var id: IOPMAssertionID
    var releaseID: (@Sendable (IOPMAssertionID) -> IOReturn)?

    deinit { _ = releaseID?(id) }

    consuming func release() throws(HostError) {
        let release = try query.require(releaseID.take())
        try query.check(release(id))
    }
}

extension SystemSleep {
    public struct Assertion: ~Copyable, Sendable {
        @MemberwiseInit(.public) public struct Kind: RawRepresentable, Codable, CodingKeyRepresentable, Hashable, Sendable {
            public static let preventUserIdleSystemSleep = Self(rawValue: kIOPMAssertPreventUserIdleSystemSleep)
            public static let preventUserIdleDisplaySleep = Self(rawValue: kIOPMAssertPreventUserIdleDisplaySleep)
            public static let preventDiskIdle = Self(rawValue: kIOPMAssertPreventDiskIdle)
            public static let networkClientActive = Self(rawValue: kIOPMAssertNetworkClientActive)

            public let rawValue: String
        }

        @MemberwiseInit(.public) public struct Request: Sendable {
            @Init(label: "_") public let kind: Kind
            public let reason: String
            public var details: String? = nil
            public var localization: (reason: String, bundle: Bundle)? = nil
            public var frameworkID: String? = nil
            public var plugInID: String? = nil

            fileprivate var query: HostQuery { .sleepAssertion(reason) }

            public func hold(for duration: Duration) throws(HostError) { _ = try create(timeout: (duration, kIOPMAssertionTimeoutActionRelease), through: Calls()) }

            fileprivate func create(timeout: (duration: Duration, action: String)?, through calls: Calls) throws(HostError) -> IOPMAssertionID {
                let seconds = try timeout.map { limit throws(HostError) in try query.seconds(limit.duration) }
                let properties: [String: Any?] = [
                    kIOPMAssertionTypeKey: kind.rawValue, kIOPMAssertionNameKey: reason, kIOPMAssertionDetailsKey: details, kIOPMAssertionHumanReadableReasonKey: localization?.reason,
                    kIOPMAssertionLocalizationBundlePathKey: localization?.bundle.bundlePath, kIOPMAssertionFrameworkIDKey: frameworkID, kIOPMAssertionPlugInIDKey: plugInID,
                    kIOPMAssertionTimeoutKey: seconds, kIOPMAssertionTimeoutActionKey: timeout?.action
                ]
                return try query.assertionID { id in calls.create(properties.compactMapValues(\.self), &id) }
            }
        }

        public enum Timeout: Hashable, Sendable {
            case turnOff(after: Duration)
            case log(after: Duration)
        }

        public struct Status: Equatable, Sendable {
            public let kind: Kind
            public let reason: String
            public let details: String?
            public let isActive: Bool
            public let retainCount: Int?

            init(_ properties: [String: Any], query: HostQuery) throws(HostError) {
                kind = try Kind(rawValue: query.decode(properties[kIOPMAssertionTypeKey]))
                reason = try query.decode(properties[kIOPMAssertionNameKey])
                details = try properties[kIOPMAssertionDetailsKey].map(query.decode)
                isActive = try query.assertionIsActive(properties)
                retainCount = try properties[kIOPMAssertionRetainCountKey].map(query.decode)
            }
        }

        struct Calls: Sendable {
            var create: @Sendable ([String: Any], inout IOPMAssertionID) -> IOReturn = { properties, id in unsafe IOPMAssertionCreateWithProperties(properties as CFDictionary, &id) }
            var setTimeout: @Sendable (IOPMAssertionID, Double) -> IOReturn = { id, seconds in IOPMAssertionSetProperty(id, kIOPMAssertionTimeoutKey as CFString, seconds as NSNumber) }
            var setActive: @Sendable (IOPMAssertionID, Bool) -> IOReturn = { id, active in
                IOPMAssertionSetProperty(id, kIOPMAssertionLevelKey as CFString, (active ? kIOPMAssertionLevelOn : kIOPMAssertionLevelOff) as NSNumber)
            }
            var properties: @Sendable (IOPMAssertionID) -> CFDictionary? = { id in unsafe IOPMAssertionCopyProperties(id)?.takeRetainedValue() }
            var release: @Sendable (IOPMAssertionID) -> IOReturn = { id in IOPMAssertionRelease(id) }
        }

        private let calls: Calls
        private let held: PowerAssertion

        public init(_ kind: Kind, reason: String, timeout: Duration? = nil) throws(HostError) { try self.init(kind, reason: reason, timeout: timeout, through: Calls()) }

        public init(_ request: Request, timeout: Timeout? = nil) throws(HostError) { try self.init(request, timeout: timeout, through: Calls()) }

        init(_ kind: Kind, reason: String, timeout: Duration?, through calls: Calls) throws(HostError) {
            try self.init(Request(kind, reason: reason), timeout: timeout.map(Timeout.turnOff(after:)), through: calls)
        }

        init(_ request: Request, timeout: Timeout?, through calls: Calls) throws(HostError) {
            self.calls = calls
            let limit: (Duration, String)? =
                switch timeout {
                case .turnOff(let duration): (duration, kIOPMAssertionTimeoutActionTurnOff)
                case .log(let duration): (duration, kIOPMAssertionTimeoutActionLog)
                case nil: nil
                }
            held = try PowerAssertion(query: request.query, id: request.create(timeout: limit, through: calls), releaseID: calls.release)
        }

        public var status: Status { get throws(HostError) { try Status(held.query.decode(calls.properties(held.id)), query: held.query) } }

        public func setActive(_ active: Bool) throws(HostError) { try held.query.check(calls.setActive(held.id, active)) }
        public func rearm(timeout: Duration) throws(HostError) { try held.query.check(calls.setTimeout(held.id, held.query.seconds(timeout))) }
        public consuming func release() throws(HostError) { try held.release() }
    }

    public static func assertions() throws(HostError) -> Set<Assertion.Kind> {
        let levels: [String: Int] = try unsafe HostQuery.powerManagement.powerTable(IOPMCopyAssertionsStatus)
        return Set(levels.lazy.filter { _, level in level != kIOPMAssertionLevelOff }.map { name, _ in Assertion.Kind(rawValue: name) })
    }

    public static func assertions(of process: ProcessInstance) throws(HostError) -> [Assertion.Kind: [String]] {
        try process.read(
            mapping: { code in .system(.process(process.pid), code) },
            { () throws(HostError) in try assertions(of: process.pid, in: unsafe HostQuery.powerManagement.powerTable(IOPMCopyAssertionsByProcess)) })
    }

    static func assertions(of pid: pid_t, in table: NSDictionary) throws(HostError) -> [Assertion.Kind: [String]] {
        let query = HostQuery.powerManagement
        let rows: [[String: Any]] = try table[pid as NSNumber].map(query.decode) ?? []
        let held = try rows.filter(query.assertionIsActive).map { row throws(HostError) -> (kind: Assertion.Kind, reason: String) in
            try (Assertion.Kind(rawValue: query.decode(row[kIOPMAssertionTypeKey])), query.decode(row[kIOPMAssertionNameKey]))
        }
        return Dictionary(grouping: held, by: \.kind).mapValues { assertions in Set(assertions.lazy.map(\.reason)).sorted() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HostQuery {
    func assertionID(renewing previous: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID), _ declare: (inout IOPMAssertionID) -> IOReturn) throws(HostError) -> IOPMAssertionID {
        var id = previous
        try check(declare(&id))
        try HostError.require(id != kIOPMNullAssertionID, .absent(self))
        return id
    }

    func powerTable<Table>(_ read: (UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> IOReturn) throws(HostError) -> Table {
        var output: Unmanaged<CFDictionary>?
        let status = unsafe read(&output)
        let table = unsafe output?.takeRetainedValue()
        try check(status)
        return try decode(table)
    }

    fileprivate func assertionIsActive(_ properties: [String: Any]) throws(HostError) -> Bool {
        let level: Int = try decode(properties[kIOPMAssertionLevelKey])
        return switch level {
        case kIOPMAssertionLevelOn: true
        case kIOPMAssertionLevelOff: false
        default: throw .unrecognized(self, String(level))
        }
    }

    fileprivate func seconds(_ limit: Duration) throws(HostError) -> Double {
        let seconds = limit / .seconds(1)
        try HostError.require(seconds > 0, .outOfRange(self, seconds))
        return seconds
    }
}
