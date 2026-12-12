package import AppKit
internal import AsyncAlgorithms
package import Errors
package import Foundation
package import Processes
internal import System

// --- [MODELS] --------------------------------------------------------------------------

@dynamicMemberLookup package struct RunningApplication: Hashable, Sendable {
    package let application: NSRunningApplication
    package let process: ProcessInstance

    package var bundleURL: URL? { application.bundleURL.map(Installation.resolvedDirectory) }

    package subscript<Value>(dynamicMember keyPath: KeyPath<NSRunningApplication, Value>) -> Value { application[keyPath: keyPath] }
}

extension NSRunningApplication { package var displayName: String { localizedName ?? bundleIdentifier ?? "process \(processIdentifier)" } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    package init(_ application: NSRunningApplication) throws(DomainError<ApplicationReason>) {
        let process: ProcessInstance =
            switch (application.isTerminated, application.processIdentifier) {
            case (false, 1...): try DomainError<ApplicationReason>.catching(subject: application.displayName) { try ProcessInstance(of: application.processIdentifier) }
            case (false, _), (true, _): throw .init(subject: application.displayName, reason: .notRunning)
            }
        self.init(application: application, process: process)
    }

    package static func all(matching filter: (NSRunningApplication) -> Bool = { _ in true }) throws(DomainError<ApplicationReason>) -> [Self] {
        try NSWorkspace.shared.runningApplications.filter(filter).map { application throws(DomainError<ApplicationReason>) -> Self? in
            switch Result(catching: { () throws(DomainError<ApplicationReason>) in try Self(application) }) {
            case .success(let running): running
            case .failure(let failure) where [.notRunning, .system(.noSuchProcess)].contains(failure.reason): nil
            case .failure(let failure): throw failure
            }
        }.compactMap(\.self)
    }

    package func wait<Value: Equatable & Sendable>(for property: KeyPath<NSRunningApplication, Value>, equals target: Value) async -> Bool {
        let (outcomes, outcome) = AsyncStream<Bool?>.makeStream()
        let observations = [
            application.observe(property, options: [.initial, .new]) { _, change in outcome.yield(change.newValue == target ? true : nil) },
            application.observe(\.isTerminated, options: [.initial, .new]) { _, change in outcome.yield(change.newValue == true ? false : nil) }
        ]
        defer { observations.forEach { observation in observation.invalidate() } }
        return await outcomes.compacted().first { _ in true } ?? false
    }
}
