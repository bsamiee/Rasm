package import AppKit
package import Errors
package import Foundation
package import Processes
internal import System
package import Trust

// --- [MODELS] --------------------------------------------------------------------------

@dynamicMemberLookup
package struct RunningApplication: Hashable, Sendable {
    package let application: NSRunningApplication
    package let process: ProcessInstance

    package var bundleURL: URL? { application.bundleURL.map(Installation.resolvedDirectory) }
    package var displayName: String { application.localizedName ?? application.bundleIdentifier ?? "process \(process.pid)" }

    package init(_ application: NSRunningApplication) throws(DomainError<ApplicationReason>) {
        let name = application.localizedName ?? application.bundleIdentifier ?? "process \(application.processIdentifier)"
        guard !application.isTerminated, application.processIdentifier > 0 else {
            throw DomainError<ApplicationReason>(subject: name, reason: .notRunning)
        }
        process = try Self.resolveProcess(pid: application.processIdentifier, subject: name)
        self.application = application
    }

    package init(application: NSRunningApplication, process: ProcessInstance) {
        (self.application, self.process) = (application, process)
    }

    package subscript<Value>(dynamicMember keyPath: KeyPath<NSRunningApplication, Value>) -> Value {
        application[keyPath: keyPath]
    }

    private static func resolveProcess(pid: pid_t, subject: String) throws(DomainError<ApplicationReason>) -> ProcessInstance {
        do throws(Errno) {
            return try ProcessInstance(of: pid)
        } catch {
            throw DomainError<ApplicationReason>(subject: subject, reason: .system(error))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    package static func current() throws(DomainError<ApplicationReason>) -> Self {
        try Self(.current)
    }

    package static func all(matching filter: (NSRunningApplication) -> Bool = { _ in true }) throws(DomainError<ApplicationReason>) -> [Self] {
        try NSWorkspace.shared.runningApplications
            .filter(filter)
            .map { application throws(DomainError<ApplicationReason>) -> Self? in
                do throws(DomainError<ApplicationReason>) {
                    return try Self(application)
                } catch  where error.reason == .notRunning || error.reason == .system(.noSuchProcess) {
                    return nil
                }
            }
            .compactMap(\.self)
    }

    package static func matching(bundleIdentifier: String) throws(DomainError<ApplicationReason>) -> [Self] {
        try all { application in application.bundleIdentifier == bundleIdentifier }
    }

    package func runsInstalledCode() throws(DomainError<TrustReason>) -> Bool {
        try CodeSignature.runsInstalledCode(process)
    }

    package func wait<Value: Equatable & Sendable>(for property: KeyPath<NSRunningApplication, Value>, equals target: Value) async -> Bool {
        guard application[keyPath: property] != target else { return true }
        let (matched, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observations: [NSKeyValueObservation] = [
            application.observe(property, options: [.initial, .new]) { _, change in
                if change.newValue == target {
                    continuation.yield(true)
                    continuation.finish()
                }
            },
            application.observe(\.isTerminated, options: [.initial, .new]) { _, change in
                if change.newValue == true {
                    continuation.yield(false)
                    continuation.finish()
                }
            },
        ]
        defer { for observation in observations { observation.invalidate() } }
        return await matched.first { _ in true } ?? false
    }

    @discardableResult package func activate() -> Bool { application.activate() }
    @discardableResult package func hide() -> Bool { application.hide() }
    @discardableResult package func unhide() -> Bool { application.unhide() }
    @discardableResult package func terminate() -> Bool { application.terminate() }
    @discardableResult package func forceTerminate() -> Bool { application.forceTerminate() }
}
