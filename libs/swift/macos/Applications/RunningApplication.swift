package import AppKit
package import Foundation
package import Processes
import System
package import Trust

// --- [MODELS] --------------------------------------------------------------------------

package struct RunningApplication: Hashable, Sendable {
    package let application: NSRunningApplication
    package let process: ProcessInstance

    package var bundleIdentifier: String? { application.bundleIdentifier }
    package var bundleURL: URL? { application.bundleURL.map(Installation.resolvedDirectory) }
    package var executableURL: URL? { application.executableURL }
    package var localizedName: String? { application.localizedName }
    package var displayName: String { application.localizedName ?? application.bundleIdentifier ?? "process \(process.pid)" }
    package var launchDate: Date? { application.launchDate }
    package var isActive: Bool { application.isActive }
    package var isHidden: Bool { application.isHidden }
    package var isFinishedLaunching: Bool { application.isFinishedLaunching }
    package var isTerminated: Bool { application.isTerminated }
    package var activationPolicy: NSApplication.ActivationPolicy { application.activationPolicy }

    package init(_ application: NSRunningApplication) throws(ApplicationError) {
        let name = application.localizedName ?? application.bundleIdentifier ?? "process \(application.processIdentifier)"
        guard !application.isTerminated, application.processIdentifier > 0 else {
            throw ApplicationError(subject: name, reason: .notRunning)
        }
        process = try Result { () throws(Errno) in try ProcessInstance(of: application.processIdentifier) }
            .mapError { error in ApplicationError(subject: name, reason: .system(error)) }
            .get()
        self.application = application
    }

    package init(application: NSRunningApplication, process: ProcessInstance) {
        (self.application, self.process) = (application, process)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    package static func current() throws(ApplicationError) -> Self {
        try Self(.current)
    }

    package static func all(matching filter: (NSRunningApplication) -> Bool = { _ in true }) throws(ApplicationError) -> [Self] {
        try NSWorkspace.shared.runningApplications
            .filter(filter)
            .map { application throws(ApplicationError) -> Self? in
                do throws(ApplicationError) {
                    return try Self(application)
                } catch  where error.reason == .notRunning || error.reason == .system(.noSuchProcess) {
                    return nil
                }
            }
            .compactMap(\.self)
    }

    package static func matching(bundleIdentifier: String) throws(ApplicationError) -> [Self] {
        try all { application in application.bundleIdentifier == bundleIdentifier }
    }

    package func runsInstalledCode() throws(TrustError) -> Bool {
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
