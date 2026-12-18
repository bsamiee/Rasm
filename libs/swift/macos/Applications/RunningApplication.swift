public import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
package import Foundation
public import Processes
internal import System

// --- [MODELS] --------------------------------------------------------------------------

@dynamicMemberLookup public struct RunningApplication: Hashable, Sendable {
    public let application: NSRunningApplication
    public let process: ProcessInstance

    public var isAlive: Bool { !application.isTerminated && !process.hasExited }

    package var bundleURL: URL? { application.bundleURL.flatMap { bundle in FilePath(bundle) == application.executableURL.flatMap(FilePath.init) ? nil : Installation.resolvedDirectory(bundle) } }

    public subscript<Value>(dynamicMember keyPath: KeyPath<NSRunningApplication, Value>) -> Value { application[keyPath: keyPath] }
}

extension NSRunningApplication {
    package var displayName: String { localizedName ?? bundleIdentifier ?? "process \(processIdentifier)" }

    package func matches(_ predicate: NSPredicate) -> Bool { Installation.matches(predicate, bundleIdentifier: bundleIdentifier, displayName: localizedName, bundle: bundleURL) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RunningApplication {
    public static var frontmost: Self? { get throws(ApplicationError) { try NSWorkspace.shared.frontmostApplication.flatMap(live) } }

    public static var menuBarOwner: Self? { get throws(ApplicationError) { try NSWorkspace.shared.menuBarOwningApplication.flatMap(live) } }

    public init(_ application: NSRunningApplication) throws(ApplicationError) {
        let process: ProcessInstance =
            switch application.isTerminated || application.processIdentifier < 1 ? nil : application.processIdentifier {
            case let pid?:
                try ApplicationError.catching(
                    as: { (code: Errno) -> ApplicationError.Reason in code == .noSuchProcess ? .notRunning : .system(code) }, { () throws(Errno) in try ProcessInstance(of: pid) })
            case nil: throw .init(.notRunning)
            }
        self =
            switch NSRunningApplication(processIdentifier: process.pid) {
            case let current? where current.isEqual(application) && !current.isTerminated && !process.hasExited: Self(application: application, process: process)
            default: throw .init(.notRunning)
            }
    }

    public init(_ process: ProcessInstance) throws(ApplicationError) {
        self =
            switch try NSRunningApplication(processIdentifier: process.pid).map(Self.init(_:)) {
            case let running? where running.process == process: running
            default: throw .init(.notRunning)
            }
    }

    public static func all(matching filter: (NSRunningApplication) -> Bool = { _ in true }) throws(ApplicationError) -> [Self] {
        try NSWorkspace.shared.runningApplications.filter(filter).map(live).compactMap(\.self)
    }

    private static func live(_ application: NSRunningApplication) throws(ApplicationError) -> Self? {
        switch Result(catching: { () throws(ApplicationError) in try Self(application) }) {
        case .success(let running): running
        case .failure(let failure) where failure.reason == .notRunning: nil
        case .failure(let failure): throw failure
        }
    }

    public func wait<Value: Equatable & Sendable>(for property: KeyPath<NSRunningApplication, Value>, equals target: Value) async -> Bool {
        let (outcomes, outcome) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let isTermination = property == \NSRunningApplication.isTerminated
        let observations = [
            application.observe(\.isTerminated, options: [.initial, .new]) { _, change in _ = change.newValue == true ? outcome.yield(isTermination && (true as? Value) == target) : nil },
            application.observe(property, options: [.initial, .new]) { _, change in _ = change.newValue == target ? outcome.yield(true) : nil }
        ]
        defer { observations.forEach { observation in observation.invalidate() } }
        let first: @Sendable () async -> Bool = { await outcomes.first { _ in true } == true }
        let matched: Bool =
            switch isTermination {
            case true: await first()
            case false: await Task.race(first, until: { [process] in await process.exits().first { result in result[case: \.success] != nil }.map { _ in Result<Bool, Never>.success(false) } })
            }
        return matched && (isTermination ? application[keyPath: property] == target : isAlive)
    }

    public func activate(options: NSApplication.ActivationOptions = [], unhide: Bool = true) async throws(ApplicationError) {
        switch (isAlive, application.activationPolicy) {
        case (false, _): throw .init(.notRunning)
        case (true, .regular), (true, .accessory): ()
        case (true, _): throw .init(.refused)
        }
        _ = unhide && application.isHidden ? application.unhide() : nil
        let yielded: Bool =
            switch NSRunningApplication.current.isActive && !application.isEqual(NSRunningApplication.current) ? application : nil {
            case let target?:
                await MainActor.run {
                    switch NSApp {
                    case let current?:
                        current.yieldActivation(to: target)
                        return true
                    case nil: return false
                    }
                }
            case nil: false
            }
        switch yielded ? application.activate(from: .current, options: options) : application.activate(options: options) {
        case true: ()
        case false: throw .init(isAlive ? .refused : .notRunning)
        }
    }

    public func quit(within limit: Duration) async throws(ApplicationError) {
        switch !isAlive || application.terminate() || !isAlive {
        case true: ()
        case false: throw .init(.refused)
        }
        let terminated = try await Task.withTimeout(limit, expired: ApplicationError(.refused)) { () async throws(ApplicationError) in await wait(for: \.isTerminated, equals: true) }
        try ApplicationError.catching { try Task.checkCancellation() }
        switch terminated {
        case true: ()
        case false: throw .init(.refused)
        }
    }

    public static func relaunching<Value>(bundleIdentifier: String, within limit: Duration, _ work: () async -> Value) async throws(ApplicationError) -> (value: Value, reopened: [Self]) {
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
        let active = try frontmost
        let front: Self? = try active?.activationPolicy == .regular ? active : menuBarOwner
        let reopened = try await running.filter { entry in !entry.instance.isAlive }.concurrentMap { entry async throws(ApplicationError) -> Self in
            let reopened = try await withTaskCancellationShield { () async throws(ApplicationError) -> Self in
                try await entry.installation.open(stateRestoration: .restore) { configuration in (configuration.activates, configuration.hides) = (entry.activates, entry.hides) }
            }
            let restore: Self? =
                switch (entry.activates, front) {
                case (false, let previous?) where previous.isAlive && previous != reopened && reopened.isActive: previous
                case (false, let previous?) where previous.isAlive && previous != reopened:
                    await Task.withTimeout(limit) {
                        await Task.race(
                            { () async -> Bool in await reopened.wait(for: \.isActive, equals: true) },
                            until: { () async -> Result<Bool, Never>? in
                                _ = await reopened.wait(for: \.isFinishedLaunching, equals: true)
                                return .success(reopened.isActive)
                            })
                    } == true ? previous : nil
                default: nil
                }
            switch restore {
            case let previous? where previous.isAlive && !previous.isActive: _ = await Result { () async throws(ApplicationError) in try await previous.activate(unhide: false) }
            case .some, nil: ()
            }
            return reopened
        }
        return (try outcome.get(), reopened)
    }
}
