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
    public enum Role: Sendable {
        case frontmost
        case menuBarOwner
    }

    public let application: NSRunningApplication
    public let process: ProcessInstance

    public init(_ application: NSRunningApplication) throws(ApplicationError) {
        let pid = application.processIdentifier
        try ApplicationError.require(pid > 0 && !application.isTerminated, .notRunning)
        let instance = try Self(ApplicationError.catching(ProcessInstance(of: pid)) { code in code == .noSuchProcess ? .notRunning : .system(code) })
        try ApplicationError.require(instance.application.isEqual(application), .notRunning)
        self = instance
    }

    public init(_ process: ProcessInstance) throws(ApplicationError) {
        application = try ApplicationError.require(NSRunningApplication(processIdentifier: process.pid), or: .notRunning)
        self.process = process
        try requireLive()
    }

    public var isAlive: Bool { (try? requireLive()) != nil }

    public var displayName: String { application.localizedName ?? application.bundleIdentifier ?? "process \(process.pid)" }

    public var bundleURL: URL? {
        application.bundleURL.flatMap { bundle in
            let isExecutable = FilePath(bundle).map { path in application.executableURL.flatMap(FilePath.init) == path } ?? false
            return isExecutable ? nil : Installation.resolvedDirectory(bundle)
        }
    }

    public var installation: Installation { get throws(ApplicationError) { try Installation(resolvedDirectory: ApplicationError.require(bundleURL, or: .absent)) } }

    public subscript<Value>(dynamicMember keyPath: KeyPath<NSRunningApplication, Value>) -> Value { application[keyPath: keyPath] }

    package func requireLive() throws(ApplicationError) {
        try ApplicationError.require(!application.isTerminated && application.processIdentifier == process.pid, .notRunning)
        try ApplicationError.require(ApplicationError.catching(process.presence(), as: ApplicationError.system) == .living, .notRunning)
    }

    static func present(_ resolve: () throws(ApplicationError) -> Self) throws(ApplicationError) -> Self? { do throws(ApplicationError) { return try resolve() } catch .notRunning { return nil } }

    static func live(_ application: NSRunningApplication) throws(ApplicationError) -> Self? { try present { () throws(ApplicationError) in try Self(application) } }

    func living() throws(ApplicationError) -> Self? {
        try Self.present { () throws(ApplicationError) in
            try requireLive()
            return self
        }
    }

    // --- [OBSERVATION]

    @MainActor public static var frontmost: Self? { get throws(ApplicationError) { try NSWorkspace.shared.frontmostApplication.flatMap(live) } }
    @MainActor public static var menuBarOwner: Self? { get throws(ApplicationError) { try NSWorkspace.shared.menuBarOwningApplication.flatMap(live) } }
    @MainActor public static var listed: [NSRunningApplication] { NSWorkspace.shared.runningApplications }

    public static func all(matching filter: (NSRunningApplication) -> Bool = { _ in true }) async throws(ApplicationError) -> [Self] {
        let applications = await listed
        return try applications.filter(filter).map(live).compactMap(\.self)
    }

    @MainActor public static func changes(of role: Role) -> some AsyncSequence<Result<Self?, ApplicationError>, Never> & Sendable {
        let key: KeyPath<NSWorkspace, NSRunningApplication?> =
            switch role {
            case .frontmost: \.frontmostApplication
            case .menuBarOwner: \.menuBarOwningApplication
            }
        let changes: AsyncStream<Result<Self?, ApplicationError>> = observations(buffering: .unbounded) { output in
            let observation = NSWorkspace.shared.observe(key, options: [.initial, .new]) { _, change in
                switch change.newValue {
                case let application?: output.yield(Result { () throws(ApplicationError) in try application.flatMap(live) })
                case nil: ()
                }
            }
            return { observation.invalidate() }
        }
        return changes.removeDuplicates { earlier, later in !Task.isCancelled && sameProcess(earlier.map { $0?.process }, later.map { $0?.process }) }.prefix { _ in !Task.isCancelled }
    }

    @MainActor public static func listingChanges() -> some AsyncSequence<Void, Never> & Sendable {
        let changes: AsyncStream<Void> = observations(buffering: .bufferingNewest(1)) { output in
            let observation = NSWorkspace.shared.observe(\.runningApplications, options: .initial) { _, _ in output.yield() }
            return { observation.invalidate() }
        }
        return changes.prefix { _ in !Task.isCancelled }
    }

    @MainActor static func observations<Element: Sendable>(
        buffering policy: AsyncStream<Element>.Continuation.BufferingPolicy, _ register: (AsyncStream<Element>.Continuation) -> @Sendable () -> Void
    ) -> AsyncStream<Element> {
        let (stream, output) = AsyncStream<Element>.makeStream(bufferingPolicy: policy)
        let invalidate = register(output)
        output.onTermination = { _ in invalidate() }
        return stream
    }

    static func sameProcess(_ earlier: Result<ProcessInstance?, ApplicationError>, _ later: Result<ProcessInstance?, ApplicationError>) -> Bool {
        switch (earlier, later) {
        case (.success(let before), .success(let now)): before == now
        case (.failure, _), (_, .failure): false
        }
    }

    public func wait<Value: Equatable & Sendable>(for property: KeyPath<NSRunningApplication, Value>, equals target: Value) async -> Bool {
        let outlivesProcess = property == \NSRunningApplication.isTerminated && target as? Bool == true
        let (matches, match) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = application.observe(property, options: [.initial, .new]) { _, change in
            switch change.newValue {
            case target: match.yield()
            default: ()
            }
        }
        defer { observation.invalidate() }
        let matched: @Sendable () async -> Bool = { await matches.contains { _ in true } }
        let observed = await outlivesProcess || application[keyPath: property] == target ? matched() : Task.race(matched, against: { [self] in await terminated() ? .success(false) : nil })
        return observed && !Task.isCancelled && application[keyPath: property] == target && (outlivesProcess || isAlive)
    }

    // --- [ACTIVATION]

    private var refusal: ApplicationError {
        switch Result(catching: living) {
        case .success(.some): .refused
        case .success(nil): .notRunning
        case .failure(let failure): failure
        }
    }

    @MainActor public func activate(options: NSApplication.ActivationOptions = [], unhide: Bool = true) throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        try requireLive()
        try ApplicationError.require(application.activationPolicy == .regular || application.activationPolicy == .accessory, .refused)
        try ApplicationError.require(!unhide || !application.isHidden || application.unhide() || !application.isHidden, refusal)
        let current = NSRunningApplication.current
        let yielded = current.isActive && !application.isEqual(current) && NSApp?.yieldActivation(to: application) != nil
        try ApplicationError.require(yielded ? application.activate(from: current, options: options) : application.activate(options: options), refusal)
    }

    // --- [TERMINATION]

    public func quit(within limit: Duration) async throws(ApplicationError) { try await requestTermination(by: ContinuousClock.now.advanced(by: limit))() }

    @MainActor private func requestTermination(by deadline: ContinuousClock.Instant) throws(ApplicationError) -> @Sendable () async throws(ApplicationError) -> Void {
        do throws(ApplicationError) {
            try requireLive()
            try ApplicationError.checkDeadline(deadline)
            try ApplicationError.require(application.terminate(), refusal)
        } catch .notRunning { return {} }
        return { () async throws(ApplicationError) in
            let ended = await Task.withDeadline(at: deadline, clock: ContinuousClock(), terminated)
            try ApplicationError.require(ended == true, Task.isCancelled ? .cancelled : .terminationTimedOut)
        }
    }

    private func terminated() async -> Bool {
        await Task.race(
            { [self] in await wait(for: \.isTerminated, equals: true) },
            against: { [process] in
                _ = try? await process.waitForExit()
                return process.hasExited ? .success(true) : nil
            })
    }

    // --- [RELAUNCH]

    public static func relaunching<Value>(
        bundleIdentifier: String, within limit: Duration, _ work: () async -> Value
    ) async throws(ApplicationError) -> (value: Value, reopened: [Self], restorationFailure: ApplicationError?) {
        let deadline = ContinuousClock.now.advanced(by: limit)
        let running = try NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).map(live).compactMap(\.self)
        let slots = try await running.concurrentMap { instance async throws(ApplicationError) in
            (instance: instance, installation: try await blocking { () throws(ApplicationError) in try instance.installation }, activates: instance.isActive, hides: instance.isHidden)
        }
        var owner: Result<Self?, ApplicationError>?
        let outcome = await Result { () async throws(ApplicationError) in
            try await slots.concurrentForEach(maxConcurrent: 1) { slot async throws(ApplicationError) in
                let exit = try await slot.instance.requestTermination(by: deadline)
                try await withTaskCancellationShield { () async throws(ApplicationError) in try await exit() }
            }
            let front = await foreground()
            try ApplicationError.checkCancellation()
            owner = front
            return await work()
        }
        let restoreBy = ContinuousClock.now.advanced(by: limit)
        let (reopened, failures) = await withTaskCancellationShield { await restore(slots, ownedBy: owner, by: restoreBy) }
        return (try outcome.mapError { $0.adding(failures) }.get(), reopened, ApplicationError(failures))
    }

    @MainActor private static func foreground() -> Result<Self?, ApplicationError> {
        Result { () throws(ApplicationError) in
            let front = try frontmost
            return try front?.activationPolicy == .regular ? front : menuBarOwner
        }
    }

    @MainActor private static func restore(
        _ slots: [(instance: Self, installation: Installation, activates: Bool, hides: Bool)], ownedBy before: Result<Self?, ApplicationError>?, by deadline: ContinuousClock.Instant
    ) async -> (reopened: [Self], failures: [ApplicationError?]) {
        let after = foreground()
        func keepsOwner(_ reading: Result<Self?, ApplicationError>) -> Bool { sameProcess(after.map { $0?.process }, reading.map { $0?.process }) }
        var failures = slots.isEmpty ? [] : [before, after].map { $0?[case: \.failure] }
        var isUndisturbed = before.map(keepsOwner) == true
        var reopened: [(instance: Self, activated: Bool)] = []
        await slots.async.filter { $0.instance.process.hasExited }.forEach { slot in
            do throws(ApplicationError) {
                try ApplicationError.checkDeadline(deadline)
                let known = slots.map { $0.instance } + reopened.map { $0.instance }
                let existing = try await Set(slot.installation.instances(countingStarting: true) + known).filter { $0.isAlive && slot.installation.runs($0.application) }
                let copies = slots.count { $0.installation.url == slot.installation.url }
                switch existing.count {
                case copies...: ()
                default:
                    var activated = false
                    let copy = try await slot.installation.open(documents: [], existing: Array(existing), by: deadline, stateRestoration: .restore) { configuration in
                        let current = foreground()
                        isUndisturbed = isUndisturbed && keepsOwner(current)
                        activated = slot.activates && isUndisturbed
                        failures.append(current[case: \.failure])
                        (configuration.activates, configuration.hides, configuration.createsNewApplicationInstance) = (activated, slot.hides, copies > 1)
                    }
                    reopened.append((copy, activated))
                }
            } catch { failures += error == .deadlineExpired && failures.contains(error) ? [] : [error] }
        }
        let copies = reopened.map { $0.instance }
        let activated = reopened.first { $0.activated }?.instance
        let isContested = !copies.isEmpty && (activated == nil || copies.count > 1)
        let owner = isContested ? activated ?? after[case: \.success].flatMap(\.self) : nil
        do throws(ApplicationError) { try await owner?.reclaimForeground(from: copies, by: deadline) } catch { failures.append(error) }
        return (copies, failures)
    }

    @MainActor private func reclaimForeground(from reopened: [Self], by deadline: ContinuousClock.Instant) async throws(ApplicationError) {
        let ready = await Task.withDeadline(at: deadline, clock: ContinuousClock()) { await reopened.concurrentMap { instance in await instance.wait(for: \.isFinishedLaunching, equals: true) } }
        try ApplicationError.require(ready != nil && ContinuousClock.now < deadline, .deadlineExpired)
        switch try Self.frontmost {
        case let front? where front != self && reopened.contains(front): try activate(unhide: false)
        default: ()
        }
    }
}
