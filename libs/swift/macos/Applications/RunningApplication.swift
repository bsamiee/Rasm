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

    public var isAlive: Bool { !application.isTerminated && application.processIdentifier == process.pid && !process.hasExited }

    public var displayName: String { application.localizedName ?? application.bundleIdentifier ?? "process \(process.pid)" }

    public var bundleURL: URL? { application.bundleURL.flatMap { bundle in FilePath(bundle) == application.executableURL.flatMap(FilePath.init) ? nil : Installation.resolvedDirectory(bundle) } }

    public var installation: Installation {
        get throws(ApplicationError) {
            switch bundleURL {
            case let bundle?: try Installation(at: bundle)
            case nil: throw .absent
            }
        }
    }

    public subscript<Value>(dynamicMember keyPath: KeyPath<NSRunningApplication, Value>) -> Value { application[keyPath: keyPath] }
}

extension RunningApplication {
    public init(_ application: NSRunningApplication) throws(ApplicationError) {
        let process: ProcessInstance =
            switch application.processIdentifier {
            case let pid where pid > 0 && !application.isTerminated: try ApplicationError.catching(ProcessInstance(of: pid)) { code in code == .noSuchProcess ? .notRunning : .system(code) }
            default: throw .notRunning
            }
        self =
            switch NSRunningApplication(processIdentifier: process.pid) {
            case let current? where current.isEqual(application) && !current.isTerminated && !process.hasExited: Self(application: application, process: process)
            default: throw .notRunning
            }
    }

    public init(_ process: ProcessInstance) throws(ApplicationError) {
        self =
            switch NSRunningApplication(processIdentifier: process.pid) {
            case let application?
            where try ApplicationError.catching(process.presence(), as: ApplicationError.system) == .living && application.processIdentifier == process.pid && !application.isTerminated:
                Self(application: application, process: process)
            default: throw .notRunning
            }
    }

    @MainActor public static var frontmost: Self? { get throws(ApplicationError) { try NSWorkspace.shared.frontmostApplication.flatMap(live) } }

    @MainActor public static var menuBarOwner: Self? { get throws(ApplicationError) { try NSWorkspace.shared.menuBarOwningApplication.flatMap(live) } }

    @MainActor public static var listed: [NSRunningApplication] { NSWorkspace.shared.runningApplications.map(\.self) }

    public static func all(matching filter: (NSRunningApplication) -> Bool = { _ in true }) async throws(ApplicationError) -> [Self] {
        let applications = await listed
        return try ApplicationError.catching { try applications.compactMap { application in filter(application) ? try live(application) : nil } }
    }

    static func live(_ application: NSRunningApplication) throws(ApplicationError) -> Self? { do throws(ApplicationError) { return try Self(application) } catch .notRunning { return nil } }

    public func wait<Value: Equatable & Sendable>(for property: KeyPath<NSRunningApplication, Value>, equals target: Value) async -> Bool {
        let isTermination = property == \NSRunningApplication.isTerminated
        switch application[keyPath: property] {
        case target: return !Task.isCancelled && (isTermination || isAlive)
        case _ where Task.isCancelled || application.isTerminated: return false
        default:
            let (outcomes, outcome) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let observation = application.observe(property, options: [.initial, .new]) { _, change in _ = change.newValue == target ? outcome.yield(true) : nil }
            defer { observation.invalidate() }
            let first: @Sendable () async -> Bool = { await outcomes.contains(true) }
            let matched =
                await isTermination
                ? first()
                : Task.race(
                    first,
                    against: { [self] in
                        do { _ = try await process.waitForExit() } catch { _ = await wait(for: \.isTerminated, equals: true) }
                        return .success(false)
                    })
            return matched && !Task.isCancelled && application[keyPath: property] == target && (isTermination || isAlive)
        }
    }

    public func activate(options: NSApplication.ActivationOptions = [], unhide: Bool = true) async throws(ApplicationError) {
        try await MainActor.run { () -> Result<Void, ApplicationError> in
            switch application.activationPolicy {
            case _ where Task.isCancelled: return .failure(.cancelled)
            case _ where !isAlive: return .failure(.notRunning)
            case .regular, .accessory:
                _ = unhide && application.isHidden && application.unhide()
                let current = NSRunningApplication.current
                let yielded = current.isActive && !application.isEqual(current) && NSApp?.yieldActivation(to: application) != nil
                return switch yielded ? application.activate(from: current, options: options) : application.activate(options: options) {
                case true: .success(())
                case false: .failure(isAlive ? .refused : .notRunning)
                }
            default: return .failure(.refused)
            }
        }.get()
    }

    public func quit(within limit: Duration) async throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        let running = isAlive
        let ended = !running && application.isTerminated
        let accepted = !running || application.terminate() || !isAlive
        let terminated: Bool? = accepted && !ended ? await Task.withDeadline(in: limit) { await wait(for: \.isTerminated, equals: true) } : ended
        try ApplicationError.checkCancellation()
        switch terminated {
        case true?: ()
        default: throw .refused
        }
    }

    public static func relaunching<Value>(
        bundleIdentifier: String, within limit: Duration, _ work: () async -> Value
    ) async throws(ApplicationError) -> (value: Value, reopened: [Self], restorationFailure: ApplicationError?) {
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        let running = try ApplicationError.catching { try applications.compactMap(live) }.map { instance throws(ApplicationError) in
            (instance: instance, installation: try instance.installation, activates: instance.isActive, hides: instance.isHidden)
        }
        let outcome = await Result { () async throws(ApplicationError) in
            try await running.async.forEach { entry async throws(ApplicationError) in
                try ApplicationError.checkCancellation()
                try await withTaskCancellationShield { () async throws(ApplicationError) in try await entry.instance.quit(within: limit) }
            }
            try ApplicationError.checkCancellation()
            return await work()
        }
        let front = await MainActor.run {
            let active = NSWorkspace.shared.frontmostApplication
            return active?.activationPolicy == .regular ? active : NSWorkspace.shared.menuBarOwningApplication
        }
        let installations = running.lazy.map { entry -> (URL, Int) in (entry.installation.url, 1) }
        let counts = Dictionary(installations, uniquingKeysWith: +)
        let replacements = await withTaskCancellationShield {
            await Array(
                running.filter { entry in !entry.instance.isAlive }.async.map { entry in
                    let opened = await Result { () async throws(ApplicationError) in
                        try await entry.installation.open(stateRestoration: .restore) { configuration in
                            (configuration.activates, configuration.hides) = (entry.activates, entry.hides)
                            configuration.createsNewApplicationInstance = counts[entry.installation.url, default: 0] > 1
                        }
                    }
                    return (opened: opened, activates: entry.activates)
                })
        }
        let reopened = replacements.compactMap { replacement in replacement.opened[case: \.success] }
        let activated = replacements.contains { replacement in replacement.activates && replacement.opened[case: \.success] != nil }
        switch front {
        case let previous? where !reopened.isEmpty && !previous.isTerminated && !activated:
            await withTaskCancellationShield {
                _ = await Task.withDeadline(in: limit) { await reopened.async.forEach { application in _ = await application.wait(for: \.isFinishedLaunching, equals: true) } }
                await MainActor.run {
                    let current = NSWorkspace.shared.frontmostApplication
                    _ = !previous.isTerminated && reopened.contains { $0.application == current } && previous.activate()
                }
            }
        default: ()
        }
        let failures = replacements.map { replacement in replacement.opened[case: \.failure] }
        return (try outcome.mapError { $0.adding(failures) }.get(), reopened, ApplicationError(failures))
    }
}
