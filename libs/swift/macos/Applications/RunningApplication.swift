package import AppKit
internal import Encoding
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
    package init(_ application: NSRunningApplication) throws(ApplicationError) {
        let live: pid_t? = application.isTerminated || application.processIdentifier < 1 ? nil : application.processIdentifier
        let process: ProcessInstance =
            switch live {
            case let pid?:
                try ApplicationError.catching(subject: application.displayName) { try ProcessInstance(of: pid) }
            case nil: throw .init(subject: application.displayName, reason: .notRunning)
            }
        self =
            switch NSRunningApplication(processIdentifier: process.pid) {
            case let current? where current.isEqual(application) && !current.isTerminated && !process.hasExited: Self(application: application, process: process)
            default: throw .init(subject: application.displayName, reason: .notRunning)
            }
    }

    package init(_ process: ProcessInstance) throws(ApplicationError) {
        let running: Self? = try NSRunningApplication(processIdentifier: process.pid).map(Self.init(_:))
        self =
            switch running {
            case let running? where running.process == process: running
            case .some, nil: throw .init(subject: process.rawValue, reason: .notRunning)
            }
    }

    package static func all(matching filter: (NSRunningApplication) -> Bool = { _ in true }) throws(ApplicationError) -> [Self] {
        try NSWorkspace.shared.runningApplications.filter(filter).map { application throws(ApplicationError) -> Self? in
            switch Result(catching: { () throws(ApplicationError) in try Self(application) }) {
            case .success(let running): running
            case .failure(let failure) where [.notRunning, .system(.noSuchProcess)].contains(failure.reason): nil
            case .failure(let failure): throw failure
            }
        }.compactMap(\.self)
    }

    package func wait<Value: Equatable & Sendable>(for property: KeyPath<NSRunningApplication, Value>, equals target: Value) async -> Bool {
        let (outcomes, outcome) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let termination = \NSRunningApplication.isTerminated
        let isTermination = property == termination
        let matchesTermination = isTermination && (true as? Value) == target
        let observations = [
            application.observe(termination, options: [.initial, .new]) { _, change in
                _ = change.newValue.flatMap { terminated in terminated ? matchesTermination : nil }.map { matched in outcome.yield(matched) }
            },
            application.observe(property, options: [.initial, .new]) { _, change in _ = change.newValue.flatMap { value in value == target ? true : nil }.map { matched in outcome.yield(matched) } }
        ]
        defer { observations.forEach { observation in observation.invalidate() } }
        let matched = await outcomes.first { _ in true } ?? false
        return matched && (isTermination ? application[keyPath: property] == target : !application.isTerminated && !process.hasExited)
    }
}
