package import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
package import Foundation
package import Processes
internal import System

// --- [MODELS] --------------------------------------------------------------------------

@dynamicMemberLookup package struct RunningApplication: Hashable, Sendable {
    package let application: NSRunningApplication
    package let process: ProcessInstance

    package var bundleURL: URL? { application.bundleURL.flatMap { bundle in FilePath(bundle) == application.executableURL.flatMap(FilePath.init) ? nil : Installation.resolvedDirectory(bundle) } }

    package subscript<Value>(dynamicMember keyPath: KeyPath<NSRunningApplication, Value>) -> Value { application[keyPath: keyPath] }
}

extension NSRunningApplication {
    package var displayName: String { localizedName ?? bundleIdentifier ?? "process \(processIdentifier)" }

    package func matches(_ predicate: NSPredicate) -> Bool { Installation.matches(predicate, bundleIdentifier: bundleIdentifier, displayName: localizedName, bundle: bundleURL) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    package init(_ application: NSRunningApplication) throws(ApplicationError) {
        let live: pid_t? = application.isTerminated || application.processIdentifier < 1 ? nil : application.processIdentifier
        let process: ProcessInstance =
            switch live {
            case let pid?: try ApplicationError.catching { try ProcessInstance(of: pid) }
            case nil: throw .init(.notRunning)
            }
        self =
            switch NSRunningApplication(processIdentifier: process.pid) {
            case let current? where current.isEqual(application) && !current.isTerminated && !process.hasExited: Self(application: application, process: process)
            default: throw .init(.notRunning)
            }
    }

    package init(_ process: ProcessInstance) throws(ApplicationError) {
        let running: Self? = try NSRunningApplication(processIdentifier: process.pid).map(Self.init(_:))
        self =
            switch running {
            case let running? where running.process == process: running
            case .some, nil: throw .init(.notRunning)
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
                let report: (() -> Void)? = change.newValue == true ? { outcome.yield(matchesTermination) } : nil
                report?()
            },
            application.observe(property, options: [.initial, .new]) { _, change in
                let report: (() -> Void)? = change.newValue == target ? { outcome.yield(true) } : nil
                report?()
            }
        ]
        defer { observations.forEach { observation in observation.invalidate() } }
        let matched = await outcomes.first { _ in true } ?? false
        return matched && (isTermination ? application[keyPath: property] == target : !application.isTerminated && !process.hasExited)
    }

    package func quit(within limit: Duration) async throws(ApplicationError) {
        application.terminate()
        _ = try await Task.withTimeout(limit, expired: ApplicationError(.refused)) { () async throws(ApplicationError) in await wait(for: \.isTerminated, equals: true) }
    }

    package static func relaunching<Value>(bundleIdentifier: String, within limit: Duration, _ work: () async -> Value) async throws(ApplicationError) -> (value: Value, reopened: [Self]) {
        let running = try all { application in application.bundleIdentifier == bundleIdentifier }.map { instance throws(ApplicationError) in
            switch instance.bundleURL {
            case let bundle?: (instance: instance, installation: try Installation(at: bundle), activates: instance.isActive, hides: instance.isHidden)
            case nil: throw .init(.absent)
            }
        }
        let outcome = await Result { () async throws(ApplicationError) in
            try await running.async.forEach { entry async throws(ApplicationError) in try await entry.instance.quit(within: limit) }
            return await work()
        }
        let reopened = try await running.filter(\.instance.isTerminated).concurrentMap { entry async throws(ApplicationError) -> Self in
            let front: NSRunningApplication? = entry.activates ? nil : NSWorkspace.shared.frontmostApplication
            let reopened = try await withTaskCancellationShield { () async throws(ApplicationError) -> Self in
                try await entry.installation.open(stateRestoration: .restore) { configuration in (configuration.activates, configuration.hides) = (entry.activates, entry.hides) }
            }
            _ = await reopened.yieldsForeground(to: front, within: limit)
            return reopened
        }
        return (try outcome.get(), reopened)
    }

    package func yieldsForeground(to front: NSRunningApplication?, within limit: Duration) async -> Bool {
        switch front {
        case nil: false
        case let front?: await Task.withTimeout(limit) { await wait(for: \.isActive, equals: true) } == true && front.activate()
        }
    }
}
