public import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
public import Foundation
public import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup public struct RunningApplication: Hashable, Sendable {
    public let application: NSRunningApplication
    public let process: ProcessInstance

    public var isAlive: Bool { !application.isTerminated && !process.hasExited }

    public var displayName: String { application.localizedName ?? application.bundleIdentifier ?? "process \(process.pid)" }

    public var bundleURL: URL? { application.bundleURL.flatMap { bundle in FilePath(bundle) == application.executableURL.flatMap(FilePath.init) ? nil : Installation.resolvedDirectory(bundle) } }

    public var installation: Installation {
        get throws(ApplicationError) {
            switch bundleURL {
            case let bundle?: try Installation(at: bundle)
            case nil: throw .init(.absent)
            }
        }
    }

    public subscript<Value>(dynamicMember keyPath: KeyPath<NSRunningApplication, Value>) -> Value { application[keyPath: keyPath] }
}

extension RunningApplication {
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

    public init(_ process: ProcessInstance, matching predicate: NSPredicate = NSPredicate(value: true)) throws(ApplicationError) {
        self =
            switch try NSRunningApplication(processIdentifier: process.pid).map(Self.init(_:)) {
            case let running? where running.process == process && running.application.matches(predicate): running
            case let running? where running.process == process: throw .init(.outsideScope)
            default: throw .init(.notRunning)
            }
    }

    public static var frontmost: Self? { get throws(ApplicationError) { try NSWorkspace.shared.frontmostApplication.flatMap(live) } }

    public static var menuBarOwner: Self? { get throws(ApplicationError) { try NSWorkspace.shared.menuBarOwningApplication.flatMap(live) } }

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
        let observation = application.observe(property, options: [.initial, .new]) { _, change in _ = change.newValue == target ? outcome.yield(true) : nil }
        defer { observation.invalidate() }
        let first: @Sendable () async -> Bool = { await outcomes.first { _ in true } == true }
        let matched: Bool =
            switch isTermination {
            case true: await first()
            case false:
                await Task.race(first, against: { [process] in await process.exits().results().first { result in result[case: \.success] != nil }.map { _ in Result<Bool, Never>.success(false) } })
            }
        return matched && application[keyPath: property] == target && (isTermination || isAlive)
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
        let terminated = await Task.withDeadline(SuspendingClock.now.advanced(by: limit)) { await wait(for: \.isTerminated, equals: true) }
        try ApplicationError.catching { try Task.checkCancellation() }
        switch terminated {
        case true?: ()
        case false?, nil: throw .init(.refused)
        }
    }

    public static func relaunching<Value>(
        bundleIdentifier: String, within limit: Duration, _ work: () async -> Value
    ) async throws(ApplicationError) -> (value: Value, reopened: [Self], restorationFailure: ApplicationError?) {
        let running = try NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).map(live).compactMap(\.self).map { instance throws(ApplicationError) in
            (instance: instance, installation: try instance.installation, activates: instance.isActive, hides: instance.isHidden)
        }
        let outcome = await Result { () async throws(ApplicationError) in
            try await running.async.forEach { entry async throws(ApplicationError) in try await entry.instance.quit(within: limit) }
            return await work()
        }
        let active = NSWorkspace.shared.frontmostApplication
        let front = active?.activationPolicy == .regular ? active : NSWorkspace.shared.menuBarOwningApplication
        let multiple = Set(Dictionary(grouping: running, by: \.installation.url).compactMap { url, instances in instances.count > 1 ? url : nil })
        let replacements = await withTaskCancellationShield {
            await Array(
                running.filter { entry in !entry.instance.isAlive }.async.map { entry in
                    let opened = await Result { () async throws(ApplicationError) in
                        try await entry.installation.open(stateRestoration: .restore) { configuration in
                            (configuration.activates, configuration.hides) = (entry.activates, entry.hides)
                            configuration.createsNewApplicationInstance = multiple.contains(entry.installation.url)
                        }
                    }
                    return (opened: opened, activates: entry.activates)
                })
        }
        let reopened = replacements.compactMap { replacement in replacement.opened[case: \.success] }
        let activated = replacements.contains { replacement in replacement.activates && replacement.opened[case: \.success] != nil }
        switch front {
        case let previous? where !previous.isTerminated && !activated:
            await withTaskCancellationShield {
                _ = await reopened.concurrentMap { application in await Task.withDeadline(SuspendingClock.now.advanced(by: limit)) { await application.wait(for: \.isFinishedLaunching, equals: true) }
                }
                let current = NSWorkspace.shared.frontmostApplication
                _ = !previous.isTerminated && current.map { foreground in reopened.contains { $0.application == foreground } } == true ? previous.activate() : nil
            }
        default: ()
        }
        let failures = replacements.compactMap { replacement in replacement.opened[case: \.failure] }
        return switch (outcome, failures.first) {
        case (.success(let value), let restoration): (value, reopened, failures.count > 1 ? ApplicationError(.attempts(failures)) : restoration)
        case (.failure(let failure), nil): throw failure
        case (.failure(let failure), .some): throw .init(.attempts([failure] + failures))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRunningApplication { func matches(_ predicate: NSPredicate) -> Bool { Installation.matches(predicate, bundleIdentifier: bundleIdentifier, displayName: localizedName, bundle: bundleURL) } }
