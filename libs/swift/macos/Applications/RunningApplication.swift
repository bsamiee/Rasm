internal import Algorithms
public import AppKit
internal import AsyncAlgorithms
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
    public var displayName: String { application.localizedName ?? application.bundleIdentifier ?? process.pid.formatted(.number.grouping(.never)) }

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

    private var refusal: ApplicationError {
        switch Result(catching: living) {
        case .success(.some): .refused
        case .success(nil): .notRunning
        case .failure(let failure): failure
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
                case let application? where !change.isPrior && change.kind == .setting: output.yield(Result { () throws(ApplicationError) in try application.flatMap(live) })
                default: ()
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

    // --- [ACTIVATION]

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
                switch try? await process.waitForExit() {
                case .exited, .statusWithheld, .unobserved(.some): .success(true)
                case .unobserved(nil): process.hasExited ? .success(true) : nil
                case nil: nil
                }
            })
    }

    // --- [RELAUNCH]

    public static func relaunching<Value>(
        bundleIdentifier: String, within limit: Duration, _ work: () async -> Value
    ) async throws(ApplicationError) -> (value: Value, reopened: [Self], restorationFailure: ApplicationError?) {
        let start = ContinuousClock.now
        try ApplicationError.checkCancellation()
        let applications = await MainActor.run { NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier) }
        let running = try applications.map(live).compactMap(\.self)
        return try await relaunching(running, within: limit, starting: start, work)
    }

    static func relaunching<Value>(
        _ running: [Self], within limit: Duration, starting start: ContinuousClock.Instant = .now, _ work: () async -> Value
    ) async throws(ApplicationError) -> (value: Value, reopened: [Self], restorationFailure: ApplicationError?) {
        try ApplicationError.checkCancellation()
        let deadline = start.advanced(by: limit)
        let captured = await MainActor.run { running.uniqued(on: \.process).map { instance in (instance: instance, activates: instance.isActive, hides: instance.isHidden) } }
        let slots = try await blocking { () throws(ApplicationError) in
            var copies: [URL: Installation] = [:]
            return try captured.map { entry throws(ApplicationError) in
                try ApplicationError.checkDeadline(deadline)
                let url = try ApplicationError.require(entry.instance.bundleURL, or: .absent)
                let copy = if let existing = copies[url] { existing } else { try Installation(resolvedDirectory: url) }
                copies[url] = copy
                try entry.instance.requireLive()
                try ApplicationError.require(copy.runs(entry.instance.application), .absent)
                return (instance: entry.instance, installation: copy, activates: entry.activates, hides: entry.hides)
            }
        }
        var owner: Result<Self?, ApplicationError>?
        let outcome = await Result { () async throws(ApplicationError) in
            try await slots.async.forEach { slot async throws(ApplicationError) in
                let exit = try await slot.instance.requestTermination(by: deadline)
                try await withTaskCancellationShield { () async throws(ApplicationError) in try await exit() }
            }
            try ApplicationError.checkCancellation()
            let front = await slots.isEmpty ? nil : foreground()
            try ApplicationError.checkCancellation()
            owner = front
            return await work()
        }
        let restoreBy = ContinuousClock.now.advanced(by: limit)
        let (reopened, failures): ([Self], [ApplicationError?]) = await slots.isEmpty ? ([], []) : withTaskCancellationShield { await restore(slots, ownedBy: owner, by: restoreBy) }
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
        var failures = [before?.failure, after.failure]
        var isUndisturbed = before.map(keepsOwner) == true
        var reopened: [(instance: Self, activated: Bool)] = []
        let originals = slots.map(\.instance)
        let installations = slots.map(\.installation)
        let required = Dictionary(grouping: installations, by: \.url).mapValues(\.count)
        var inventory: [URL: Result<[Self], ApplicationError>] = [:]
        await slots.async.forEach { slot in
            do throws(ApplicationError) {
                try ApplicationError.checkDeadline(deadline)
                let presence = try ApplicationError.catching(slot.instance.process.presence(), as: ApplicationError.system)
                let url = slot.installation.url
                let copies = required[url, default: 0]
                inventory = try await presence != .living && inventory.isEmpty ? Installation.replacements(for: installations, including: originals + reopened.map(\.instance)) : inventory
                switch presence == .living ? nil : inventory[url] {
                case .failure(let error)?: failures += failures.contains(error) ? [] : [error]
                case .success(let existing)? where existing.count < copies:
                    try ApplicationError.checkDeadline(deadline)
                    var activated = false
                    let copy = try await slot.installation.open(documents: [], existing: existing, by: deadline, stateRestoration: .restore) { configuration in
                        let current = foreground()
                        isUndisturbed = isUndisturbed && keepsOwner(current)
                        activated = slot.activates && isUndisturbed
                        failures.append(current.failure)
                        (configuration.activates, configuration.hides, configuration.createsNewApplicationInstance) = (activated, slot.hides, copies > 1)
                    }
                    reopened.append((copy, activated))
                    inventory = [:]
                default: ()
                }
            } catch { failures += error == .deadlineExpired && failures.contains(error) ? [] : [error] }
        }
        let copies = reopened.map(\.instance)
        let activated = reopened.first { $0.activated }?.instance
        let isContested = !copies.isEmpty && (activated == nil || copies.count > 1) && !failures.contains(.deadlineExpired)
        @MainActor func reclaim() async throws(ApplicationError) {
            let readiness = await Task.withDeadline(at: deadline, clock: ContinuousClock()) {
                await copies.concurrentMap { instance in await instance.wait(for: \.isFinishedLaunching, equals: true) ? nil : instance.refusal }
            }
            try ApplicationError.checkDeadline(deadline)
            let results = try ApplicationError.require(readiness, or: .deadlineExpired)
            try ApplicationError(results)?.raise()
            switch activated ?? after.success.flatMap(\.self) {
            case let owner?:
                let front = try Self.frontmost
                let wanted = front.flatMap { front in front != owner && copies.contains(front) ? owner : nil }
                let recipient = try activated == nil ? wanted?.living() : wanted
                try ApplicationError.checkDeadline(deadline)
                try recipient?.activate(unhide: false)
            case nil: break
            }
        }
        let failure = await isContested ? ApplicationError.failure(of: reclaim) : nil
        return (copies, failures + [failure])
    }
}
