public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Foundation
public import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup public struct RunningApplication: Hashable, Sendable {
    public let application: NSRunningApplication
    public let process: ProcessInstance

    public var isAlive: Bool { (try? requireLive()) != nil }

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
            switch try Self(process) {
            case let instance where instance.application.isEqual(application): instance
            default: throw .notRunning
            }
    }

    public init(_ process: ProcessInstance) throws(ApplicationError) {
        application =
            switch NSRunningApplication(processIdentifier: process.pid) {
            case let running?: running
            case nil: throw .notRunning
            }
        self.process = process
        try requireLive()
    }

    package func requireLive() throws(ApplicationError) {
        let matches = !application.isTerminated && application.processIdentifier == process.pid
        switch matches ? try ApplicationError.catching(process.presence(), as: ApplicationError.system) : .gone {
        case .living: ()
        default: throw .notRunning
        }
    }

    @MainActor public static var frontmost: Self? { get throws(ApplicationError) { try NSWorkspace.shared.frontmostApplication.flatMap(live) } }

    @MainActor public static var menuBarOwner: Self? { get throws(ApplicationError) { try NSWorkspace.shared.menuBarOwningApplication.flatMap(live) } }

    @MainActor public static var listed: [NSRunningApplication] { NSWorkspace.shared.runningApplications }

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

    public func quit(within limit: Duration) async throws(ApplicationError) { try await quit(by: .now.advanced(by: limit)) }

    private func quit(by deadline: ContinuousClock.Instant) async throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        do throws(ApplicationError) { try requireLive() } catch .notRunning { return }
        let terminated: Bool
        switch ContinuousClock.now {
        case deadline...: throw .deadlineExpired
        case _ where application.terminate():
            terminated = await Task.withDeadline(in: ContinuousClock.now.duration(to: deadline), clock: ContinuousClock()) { await wait(for: \.isTerminated, equals: true) } == true
            try ApplicationError.checkCancellation()
        default: terminated = application.isTerminated
        }
        switch terminated || process.hasExited {
        case true: ()
        case false: throw .refused
        }
    }

    public static func relaunching<Value>(
        bundleIdentifier: String, within limit: Duration, _ work: () async -> Value
    ) async throws(ApplicationError) -> (value: Value, reopened: [Self], restorationFailure: ApplicationError?) {
        let deadline = ContinuousClock.now.advanced(by: limit)
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        let running = try ApplicationError.catching { try applications.compactMap(live) }.map { instance throws(ApplicationError) in
            (instance: instance, installation: try instance.installation, activates: instance.isActive, hides: instance.isHidden)
        }
        try ApplicationError.checkCancellation()
        switch running.first {
        case nil: return (await work(), [], nil)
        case .some: ()
        }
        let foreground = { @MainActor in
            let active = NSWorkspace.shared.frontmostApplication
            return active?.activationPolicy == .regular ? active : NSWorkspace.shared.menuBarOwningApplication
        }
        let outcome = await Result { () async throws(ApplicationError) in
            try await running.async.forEach { entry async throws(ApplicationError) in
                try ApplicationError.checkCancellation()
                try await withTaskCancellationShield { () async throws(ApplicationError) in try await entry.instance.quit(by: deadline) }
            }
            try ApplicationError.checkCancellation()
            let before = await foreground()
            try ApplicationError.checkCancellation()
            return (value: await work(), before: before)
        }
        let previous = await foreground()
        let unchanged =
            switch outcome {
            case .success(let completed): completed.before == previous
            case .failure: false
            }
        let restoreBy = ContinuousClock.now.advanced(by: limit)
        let installations = running.lazy.map { entry -> (URL, Int) in (entry.installation.url, 1) }
        let counts = Dictionary(installations, uniquingKeysWith: +)
        let replacements = await withTaskCancellationShield {
            await Array(
                running.filter { entry in entry.instance.isTerminated || entry.instance.process.hasExited }.async.map { entry in
                    await Result { () async throws(ApplicationError) -> (instance: Self, activated: Bool)? in
                        let existing = try await entry.installation.runningInstances
                        let desired = counts[entry.installation.url, default: 0]
                        switch existing.count {
                        case desired...: return nil
                        default:
                            let activate = entry.activates && unchanged ? await foreground() == previous : false
                            let instance = try await entry.installation.open(documents: [], existing: existing, by: restoreBy, stateRestoration: .restore) { configuration in
                                (configuration.activates, configuration.hides) = (activate, entry.hides)
                                configuration.createsNewApplicationInstance = desired > 1
                            }
                            return (instance, activate)
                        }
                    }
                })
        }
        let opened = replacements.compactMap { result -> (instance: Self, activated: Bool)? in
            switch result {
            case .success(let copy): copy
            case .failure: nil
            }
        }
        let reopened = opened.map { $0.instance }
        let active = opened.first { $0.activated }?.instance
        let frontFailure: ApplicationError? =
            switch active?.application ?? previous {
            case let wanted? where !reopened.isEmpty && (active == nil || reopened.count > 1) && !wanted.isTerminated:
                await withTaskCancellationShield {
                    _ = await Task.withDeadline(in: ContinuousClock.now.duration(to: restoreBy), clock: ContinuousClock()) {
                        await reopened.async.forEach { application in _ = await application.wait(for: \.isFinishedLaunching, equals: true) }
                    }
                    return await MainActor.run { () -> ApplicationError? in
                        switch NSWorkspace.shared.frontmostApplication {
                        case let current? where !wanted.isEqual(current) && !wanted.isTerminated && reopened.contains(where: { $0.application.isEqual(current) && $0.isAlive }):
                            wanted.activate() ? nil : .refused
                        default: nil
                        }
                    }
                }
            default: nil
            }
        let failures =
            replacements.map { result -> ApplicationError? in
                switch result {
                case .success: nil
                case .failure(let failure): failure
                }
            } + [frontFailure]
        return (try outcome.mapError { $0.adding(failures) }.get().value, reopened, ApplicationError(failures))
    }
}
