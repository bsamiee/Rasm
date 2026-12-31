internal import Encoding
public import Foundation
internal import IOKit.pwr_mgt
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

struct PowerAssertion: ~Copyable, Sendable {
    private let reason: String
    private let releaseID: @Sendable (IOPMAssertionID) -> IOReturn
    private(set) var id = IOPMAssertionID(kIOPMNullAssertionID)

    init(reason: String, releaseID: @escaping @Sendable (IOPMAssertionID) -> IOReturn) { (self.reason, self.releaseID) = (reason, releaseID) }

    deinit {
        let release = id == kIOPMNullAssertionID ? nil : releaseID
        _ = release?(id)
    }

    var query: HostQuery { .sleepAssertion(reason) }

    mutating func acquire(_ declare: (inout IOPMAssertionID) -> IOReturn) throws(HostError) {
        var next = id
        try query.check(declare(&next))
        id = try query.require(next == kIOPMNullAssertionID ? nil : next)
    }

    consuming func release() throws(HostError) {
        let query = query
        let held = exchange(&id, with: IOPMAssertionID(kIOPMNullAssertionID))
        try query.check(releaseID(held))
    }
}

extension SystemSleep {
    public struct Assertion: ~Copyable, Sendable {
        public struct Kind: RawRepresentable, Codable, CodingKeyRepresentable, Hashable, Sendable {
            public static let preventUserIdleSystemSleep = Self(rawValue: kIOPMAssertPreventUserIdleSystemSleep)
            public static let preventUserIdleDisplaySleep = Self(rawValue: kIOPMAssertPreventUserIdleDisplaySleep)
            public static let preventDiskIdle = Self(rawValue: kIOPMAssertPreventDiskIdle)
            public static let networkClientActive = Self(rawValue: kIOPMAssertNetworkClientActive)

            public let rawValue: String

            public init(rawValue: String) { self.rawValue = rawValue }
        }

        struct Calls: Sendable {
            var create: @Sendable ([String: Any], inout IOPMAssertionID) -> IOReturn = { properties, id in unsafe IOPMAssertionCreateWithProperties(properties as CFDictionary, &id) }
            var setTimeout: @Sendable (IOPMAssertionID, Double) -> IOReturn = { id, seconds in IOPMAssertionSetProperty(id, kIOPMAssertionTimeoutKey as CFString, seconds as NSNumber) }
            var release: @Sendable (IOPMAssertionID) -> IOReturn = { id in IOPMAssertionRelease(id) }
        }

        private let setTimeout: @Sendable (IOPMAssertionID, Double) -> IOReturn
        private var held: PowerAssertion

        public init(_ kind: Kind, reason: String, timeout: Duration? = nil) throws(HostError) { try self.init(kind, reason: reason, timeout: timeout, through: Calls()) }

        init(_ kind: Kind, reason: String, timeout: Duration?, through calls: Calls) throws(HostError) {
            setTimeout = calls.setTimeout
            held = PowerAssertion(reason: reason, releaseID: calls.release)
            let seconds = try timeout.map { limit throws(HostError) in try HostQuery.sleepAssertion(reason).seconds(limit) }
            let properties: [String: Any?] = [kIOPMAssertionTypeKey: kind.rawValue, kIOPMAssertionNameKey: reason, kIOPMAssertionTimeoutKey: seconds]
            try held.acquire { id in calls.create(properties.compactMapValues(\.self), &id) }
        }

        public func rearm(timeout: Duration) throws(HostError) { try held.query.check(setTimeout(held.id, held.query.seconds(timeout))) }
        public consuming func release() throws(HostError) { try held.release() }
    }

    public static func assertions() throws(HostError) -> Set<Assertion.Kind> {
        let levels: [String: Int] = try unsafe table(IOPMCopyAssertionsStatus)
        return Set(levels.lazy.filter { _, level in level != kIOPMAssertionLevelOff }.map { name, _ in Assertion.Kind(rawValue: name) })
    }

    public static func assertions(of process: ProcessInstance) throws(HostError) -> [Assertion.Kind: [String]] {
        try process.read(mapping: { code in .system(.process(process.pid), code) }, { () throws(HostError) in try assertions(of: process.pid, in: unsafe table(IOPMCopyAssertionsByProcess)) })
    }

    static func assertions(of pid: pid_t, in table: NSDictionary) throws(HostError) -> [Assertion.Kind: [String]] {
        let query = HostQuery.powerManagement
        let rows: [[String: Any]] = try table[pid as NSNumber].map { rows throws(HostError) in try query.decode(rows) } ?? []
        let held = try rows.filter { row throws(HostError) in
            let level: Int = try query.decode(row[kIOPMAssertionLevelKey])
            try HostError.require(level == kIOPMAssertionLevelOff || level == kIOPMAssertionLevelOn, .unrecognized(query, String(level)))
            return level == kIOPMAssertionLevelOn
        }.map { row throws(HostError) -> (kind: Assertion.Kind, reason: String) in try (Assertion.Kind(rawValue: query.decode(row[kIOPMAssertionTypeKey])), query.decode(row[kIOPMAssertionNameKey])) }
        return Dictionary(grouping: held, by: \.kind).mapValues { assertions in Set(assertions.lazy.map(\.reason)).sorted() }
    }

    private static func table<Table>(_ read: (UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> IOReturn) throws(HostError) -> Table {
        var output: Unmanaged<CFDictionary>?
        let status = unsafe read(&output)
        let table = unsafe output?.takeRetainedValue()
        try HostQuery.powerManagement.check(status)
        return try HostQuery.powerManagement.decode(table)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HostQuery {
    fileprivate func seconds(_ limit: Duration) throws(HostError) -> Double {
        let seconds = limit / .seconds(1)
        return try HostError.require(seconds > 0 ? seconds : nil, or: .outOfRange(self, seconds))
    }
}
