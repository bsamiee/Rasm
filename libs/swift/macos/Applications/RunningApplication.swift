internal import Algorithms
public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreFoundation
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

    public enum Event: CaseIterable, Sendable {
        case willLaunch
        case didLaunch
        case didTerminate
        case didActivate
        case didDeactivate
        case didHide
        case didUnhide
    }

    enum ActivationTarget {
        case instance(NSRunningApplication)
        case bundle(String)

        @MainActor func yield() -> NSRunningApplication? {
            let current = NSRunningApplication.current
            switch (NSApp, self) {
            case (let sender?, .instance(let app)) where current.isActive && !app.isEqual(current):
                sender.yieldActivation(to: app)
                return current
            case (let sender?, .bundle(let identifier)) where current.isActive && current.bundleIdentifier != identifier:
                sender.yieldActivation(toApplicationWithBundleIdentifier: identifier)
                return current
            case (_, .instance), (_, .bundle): return nil
            }
        }
    }

    @MainActor private final class Registration {
        var invalidate: (@MainActor () -> Void)?

        isolated deinit { invalidate?() }
    }

    public let application: NSRunningApplication
    public let process: ProcessInstance

    public init(_ application: NSRunningApplication) throws(ApplicationError) {
        let pid = application.processIdentifier
        try ApplicationError.require(pid > 0 && !application.isTerminated, .notRunning)
        try self.init(ApplicationError.catching(ProcessInstance(of: pid)) { code in code == .noSuchProcess ? .notRunning : .system(code) })
        try ApplicationError.require(self.application.isEqual(application), .notRunning)
    }

    public init(_ process: ProcessInstance) throws(ApplicationError) {
        application = try ApplicationError.require(NSRunningApplication(processIdentifier: process.pid), or: .notRunning)
        self.process = process
        try requireLive()
    }

    public var isAlive: Bool { ApplicationError.failure(of: requireLive) == nil }
    public var displayName: String { application.localizedName ?? application.bundleIdentifier ?? process.pid.formatted(.number.grouping(.never)) }

    public var bundleURL: URL? {
        application.bundleURL.flatMap { bundle in
            let isExecutable = FilePath(bundle).map { path in application.executableURL.flatMap(FilePath.init) == path } ?? false
            return isExecutable ? nil : Installation.resolvedDirectory(bundle)
        }
    }

    public var installation: Installation { get throws(ApplicationError) { try Installation(resolvedDirectory: ApplicationError.require(bundleURL, or: .absent)) } }

    public var preferredLanguage: Locale.Language? {
        let available = (application.bundleURL ?? application.executableURL).flatMap { CFBundleCopyLocalizationsForURL($0 as CFURL) as? [String] }
        let localization = available.flatMap { languages in
            let preferred = application.bundleIdentifier.map(Installation.preferredLanguages(for:))
            return Bundle.preferredLocalizations(from: languages, forPreferences: preferred).first
        }
        return localization.map { Locale.Language(identifier: Locale.canonicalLanguageIdentifier(from: $0)) }
    }

    public subscript<Value>(dynamicMember keyPath: KeyPath<NSRunningApplication, Value>) -> Value { application[keyPath: keyPath] }

    public func requireLive() throws(ApplicationError) {
        try ApplicationError.require(!application.isTerminated && application.processIdentifier == process.pid, .notRunning)
        try ApplicationError.require(ApplicationError.catching(process.presence(), as: ApplicationError.system) == .running, .notRunning)
    }

    static func present(_ resolve: () throws(ApplicationError) -> Self) throws(ApplicationError) -> Self? { do throws(ApplicationError) { return try resolve() } catch .notRunning { return nil } }
    static func live(_ application: NSRunningApplication) throws(ApplicationError) -> Self? { try present { () throws(ApplicationError) in try Self(application) } }

    func running() throws(ApplicationError) -> Self? {
        try Self.present { () throws(ApplicationError) in
            try requireLive()
            return self
        }
    }

    private var refusal: ApplicationError { ApplicationError.failure(of: requireLive) ?? .refused }

    // --- [DISCOVERY]

    @MainActor public static var frontmost: Self? { get throws(ApplicationError) { try NSWorkspace.shared.frontmostApplication.flatMap(live) } }
    @MainActor public static var menuBarOwner: Self? { get throws(ApplicationError) { try NSWorkspace.shared.menuBarOwningApplication.flatMap(live) } }
    @MainActor public static var listed: [NSRunningApplication] { Array(NSWorkspace.shared.runningApplications) }

    public static func all(
        bundleIdentifier: String? = nil, by deadline: ContinuousClock.Instant? = nil, matching filter: (NSRunningApplication) -> Bool = { _ in true }
    ) async throws(ApplicationError) -> [Self] {
        try ApplicationError.checkDeadline(deadline)
        let candidates = await MainActor.run { bundleIdentifier.map { Array(NSRunningApplication.runningApplications(withBundleIdentifier: $0)) } ?? listed }
        let applications = candidates.filter(filter)
        return try await blocking(by: deadline) { () throws(ApplicationError) in
            try applications.map { application throws(ApplicationError) in
                try ApplicationError.checkDeadline(deadline)
                return try live(application)
            }.compactMap(\.self)
        }
    }

    // --- [OBSERVATION]

    @MainActor public static func events(_ kinds: Set<Event> = Set(Event.allCases)) -> some AsyncSequence<(event: Event, application: NSRunningApplication), Never> & Sendable {
        let center = NSWorkspace.shared.notificationCenter
        let changes: AsyncStream<(event: Event, application: NSRunningApplication)> =
            kinds.isEmpty
            ? AsyncStream { $0.finish() }
            : observations(buffering: .unbounded) { output in
                let tokens = kinds.map { kind -> NotificationCenter.ObservationToken in
                    func observe<Message: NotificationCenter.MainActorMessage>(
                        _ identifier: NotificationCenter.BaseMessageIdentifier<Message>, _ key: any KeyPath<Message, NSRunningApplication> & Sendable
                    ) -> NotificationCenter.ObservationToken where Message.Subject == NSWorkspace {
                        center.addObserver(of: NSWorkspace.self, for: identifier) { output.yield((kind, $0[keyPath: key])) }
                    }
                    return switch kind {
                    case .willLaunch: observe(.willLaunchApplication, \.application)
                    case .didLaunch: observe(.didLaunchApplication, \.application)
                    case .didTerminate: observe(.didTerminateApplication, \.application)
                    case .didActivate: observe(.didActivateApplication, \.application)
                    case .didDeactivate: observe(.didDeactivateApplication, \.application)
                    case .didHide: observe(.didHideApplication, \.application)
                    case .didUnhide: observe(.didUnhideApplication, \.application)
                    }
                }
                return { extendLifetime(tokens) }
            }
        return changes.prefix { _ in !Task.isCancelled }.singleReader()
    }

    @MainActor public static func changes(of role: Role) -> some AsyncSequence<Result<Self?, ApplicationError>, Never> & Sendable {
        let key: KeyPath<NSWorkspace, NSRunningApplication?> =
            switch role {
            case .frontmost: \.frontmostApplication
            case .menuBarOwner: \.menuBarOwningApplication
            }
        let changes = observe(key, options: [.initial, .new]) { change in Result { () throws(ApplicationError) in try change.newValue.flatMap(\.self).flatMap(live) } }
        return changes.removeDuplicates { earlier, later in sameProcess(earlier.map { $0?.process }, later.map { $0?.process }) }
    }

    @MainActor public static func listingChanges() -> some AsyncSequence<Void, Never> & Sendable { observe(\.runningApplications, buffering: .bufferingNewest(1)) { _ in () } }

    @MainActor public static func bundleChanges() -> some AsyncSequence<(opened: Set<String>, closed: Set<String>), Never> & Sendable {
        let bundles = observe(\.runningApplications) { _ in MainActor.assumeIsolated { Set(NSWorkspace.shared.runningApplications.lazy.compactMap(\.bundleIdentifier)) } }
        return bundles.adjacentPairs().compactMap { previous, current in current == previous ? nil : (opened: current.subtracting(previous), closed: previous.subtracting(current)) }
    }

    @MainActor private static func observe<Value: Sendable, Element: Sendable>(
        _ property: KeyPath<NSWorkspace, Value>, options: NSKeyValueObservingOptions = .initial, buffering policy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded,
        _ read: @escaping @Sendable (NSKeyValueObservedChange<Value>) -> Element
    ) -> some AsyncSequence<Element, Never> & Sendable {
        let changes: AsyncStream<Element> = observations(buffering: policy) { output in
            let observation = NSWorkspace.shared.observe(property, options: options) { _, change in output.yield(read(change)) }
            return { observation.invalidate() }
        }
        return changes.prefix { _ in !Task.isCancelled }.singleReader()
    }

    @MainActor static func observations<Element: Sendable>(
        buffering policy: AsyncStream<Element>.Continuation.BufferingPolicy, _ register: (AsyncStream<Element>.Continuation) -> @MainActor () -> Void
    ) -> AsyncStream<Element> {
        AsyncStream(bufferingPolicy: policy) { output in
            let registration = Registration()
            output.onTermination = { _ in extendLifetime(registration) }
            registration.invalidate = register(output)
        }
    }

    static func sameProcess(_ earlier: Result<ProcessInstance?, ApplicationError>, _ later: Result<ProcessInstance?, ApplicationError>) -> Bool {
        earlier.success.map { later.success == .some($0) } ?? false
    }

    // --- [LIFETIME]

    @MainActor public func wait<Value: Equatable & Sendable>(for property: KeyPath<NSRunningApplication, Value>, equals target: Value) async -> Bool {
        let termination = property == \NSRunningApplication.isTerminated
        func outcome() -> Bool? {
            let pid = application.processIdentifier
            return switch application[keyPath: property] {
            case _ where Task.isCancelled: false
            case target where termination && application.isTerminated: pid == process.pid || pid <= 0
            case _ where application.isTerminated || pid != process.pid: false
            case target: isAlive
            default: nil
            }
        }
        let (changes, output) = AsyncStream<Bool>.makeStream()
        let observation = application.observe(property, options: .initial) { _, _ in output.yield(false) }
        let identity = application.observe(\.processIdentifier) { _, _ in output.yield(false) }
        let ended = termination ? nil : application.observe(\.isTerminated) { _, _ in output.yield(false) }
        async let _: Void = { _ = output.yield(await processExited()) }()
        defer {
            observation.invalidate()
            identity.invalidate()
            ended?.invalidate()
        }
        var updates = changes.makeAsyncIterator()
        while let exited = await updates.next(isolation: #isolation) {
            switch outcome() {
            case let answer?: return answer
            case nil where exited: return !Task.isCancelled && termination && (target as? Bool) == true
            case nil: continue
            }
        }
        return false
    }

    public func waitForExit() async -> Bool { await wait(for: \.isTerminated, equals: true) }

    @concurrent private func processExited() async -> Bool {
        switch await Result(catching: process.waitForExit) {
        case .success(.exited), .success(.statusWithheld), .success(.unobserved(.some)): true
        case .success(.unobserved(nil)), .failure: !Task.isCancelled && process.hasExited
        }
    }

    // --- [ACTIVATION]

    @MainActor public func setHidden(_ hidden: Bool) throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        try requireLive()
        try ApplicationError.require(requestVisibility(hidden: hidden), refusal)
    }

    @MainActor func requestVisibility(hidden: Bool) -> Bool { application.isHidden == hidden || (hidden ? application.hide() : application.unhide()) || application.isHidden == hidden }

    @MainActor public func activate(options: NSApplication.ActivationOptions = [], unhide: Bool = true) throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        try requireLive()
        try ApplicationError.require(application.activationPolicy == .regular || application.activationPolicy == .accessory, .refused)
        try ApplicationError.require(!unhide || requestVisibility(hidden: false), refusal)
        let sender = ActivationTarget.instance(application).yield()
        try ApplicationError.require(sender.map { application.activate(from: $0, options: options) } ?? application.activate(options: options), refusal)
    }

    // --- [TERMINATION]

    @MainActor public func requestTermination(force: Bool = false, by deadline: ContinuousClock.Instant? = nil) throws(ApplicationError) {
        try ApplicationError.checkDeadline(deadline)
        try requireLive()
        try ApplicationError.require(force ? application.forceTerminate() : application.terminate(), refusal)
    }

    public func quit(within limit: Duration? = nil, force: Bool = false, clock: some Clock<Duration> = ContinuousClock()) async throws(ApplicationError) {
        try await beginQuit(by: limit.map { clock.now.advanced(by: $0) }, clock: clock, force: force)()
    }

    @MainActor private func beginQuit<C: Clock<Duration>>(
        by deadline: C.Instant?, clock: C = ContinuousClock(), force: Bool = false
    ) throws(ApplicationError) -> @Sendable () async throws(ApplicationError) -> Void {
        try ApplicationError.checkDeadline(deadline, clock: clock)
        do throws(ApplicationError) { try requestTermination(force: force) } catch .notRunning { return {} }
        return { () async throws(ApplicationError) in
            let ended: Bool? =
                switch deadline {
                case let deadline?: await Task.withDeadline(at: deadline, clock: clock, waitForExit)
                case nil: await waitForExit()
                }
            try ApplicationError.checkCancellation()
            let exited = try ApplicationError.require(ended, or: .terminationTimedOut)
            let remaining = try exited ? nil : ApplicationError.catching(process.presence(), as: ApplicationError.system)
            try ApplicationError.require(remaining != .running, .refused)
        }
    }

    // --- [RELAUNCH]

    public static func relaunching<Value>(
        _ running: [Self], within limit: Duration, _ work: () async -> Value
    ) async throws(ApplicationError) -> (value: Value, reopened: [Self], restorationFailure: ApplicationError?) {
        try ApplicationError.checkCancellation()
        let deadline = ContinuousClock.now.advanced(by: limit)
        let captured = await MainActor.run { running.uniqued(on: \.process).map { instance in (instance: instance, activates: instance.isActive, hides: instance.isHidden) } }
        let slots = try await blocking(by: captured.isEmpty ? nil : deadline) { () throws(ApplicationError) in
            var copies: [URL: Installation] = [:]
            return try captured.map { entry throws(ApplicationError) in
                try ApplicationError.checkDeadline(deadline)
                let url = try ApplicationError.require(entry.instance.bundleURL, or: .absent)
                let copy =
                    switch copies[url] {
                    case let copy?: copy
                    case nil: try Installation(resolvedDirectory: url)
                    }
                copies[url] = copy
                try entry.instance.requireLive()
                try ApplicationError.require(copy.runs(entry.instance.application), .absent)
                return (instance: entry.instance, installation: copy, activates: entry.activates, hides: entry.hides)
            }
        }
        let outcome = await Result { () async throws(ApplicationError) in
            try await slots.async.forEach { slot async throws(ApplicationError) in
                let exit = try await slot.instance.beginQuit(by: deadline)
                try await withTaskCancellationShield { () async throws(ApplicationError) in try await exit() }
            }
            try ApplicationError.checkCancellation()
            let front: Result<Self?, ApplicationError>? = slots.isEmpty ? nil : await foreground()
            try ApplicationError.checkCancellation()
            return (owner: front, value: await work())
        }
        let restoreBy = ContinuousClock.now.advanced(by: limit)
        let owner = outcome.success?.owner
        let (reopened, failures) = await withTaskCancellationShield { await restore(slots, ownedBy: owner, by: restoreBy) }
        return (try outcome.mapError { $0.adding(failures) }.get().value, reopened, ApplicationError(failures))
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
        let after: Result<Self?, ApplicationError> = slots.isEmpty ? .success(nil) : foreground()
        func keepsOwner(_ reading: Result<Self?, ApplicationError>) -> Bool { sameProcess(after.map { $0?.process }, reading.map { $0?.process }) }
        var failures = [before?.failure, after.failure]
        var isUndisturbed = before.map(keepsOwner) == true
        var activated: Self?
        var known = slots.map(\.instance)
        let required = Dictionary(grouping: slots.lazy.map(\.installation), by: \.url)
        var inventory: [URL: Result<[Self], ApplicationError>] = [:]
        @MainActor func reopen(_ slot: (instance: Self, installation: Installation, activates: Bool, hides: Bool)) async throws(ApplicationError) -> [Self] {
            try ApplicationError.checkDeadline(deadline)
            switch try ApplicationError.catching(slot.instance.process.presence(), as: ApplicationError.system) {
            case .running: return []
            case .absent, .zombie, .replaced: inventory = try await inventory.isEmpty ? Installation.replacements(for: required, including: known, by: deadline) : inventory
            }
            let url = slot.installation.url
            let count = required[url]?.count ?? 0
            switch try ApplicationError.require(inventory[url], or: .absent) {
            case .success(let existing) where existing.count < count:
                defer { inventory = [:] }
                var activates = false
                let copy = try await slot.installation.open(existing: existing, by: deadline, stateRestoration: .restore) { configuration in
                    let current = foreground()
                    isUndisturbed = isUndisturbed && keepsOwner(current)
                    activates = slot.activates && isUndisturbed
                    failures.append(current.failure)
                    (configuration.activates, configuration.hides, configuration.createsNewApplicationInstance) = (activates, slot.hides, count > 1)
                }
                activated = activated ?? (activates ? copy : nil)
                return [copy]
            case .success: return []
            case .failure(let error):
                failures += failures.contains(error) ? [] : [error]
                return []
            }
        }
        await slots.async.forEach { slot in
            do throws(ApplicationError) {
                let launched = try await reopen(slot)
                known += launched
            } catch { failures += error == .deadlineExpired && failures.contains(error) ? [] : [error] }
        }
        let copies = Array(known.dropFirst(slots.count))
        let isContested = !copies.isEmpty && (activated == nil || copies.count > 1) && !failures.contains(.deadlineExpired)
        @MainActor func reclaim() async throws(ApplicationError) {
            let readiness = await Task.withDeadline(at: deadline, clock: ContinuousClock()) { () async -> [ApplicationError?] in
                await copies.concurrentMap { instance in await instance.wait(for: \.isFinishedLaunching, equals: true) ? nil : instance.refusal }
            }
            try ApplicationError.checkDeadline(deadline)
            let results = try ApplicationError.require(readiness, or: .deadlineExpired)
            try ApplicationError(results)?.raise()
            let owner = activated ?? after.success.flatMap(\.self)
            let front = try owner == nil ? nil : frontmost
            let wanted = front.flatMap { $0 != owner && copies.contains($0) ? owner : nil }
            let recipient = try activated == nil ? wanted?.running() : wanted
            try ApplicationError.checkDeadline(deadline)
            try recipient?.activate(unhide: false)
        }
        let failure = await isContested ? ApplicationError.failure(of: reclaim) : nil
        return (copies, failures + [failure])
    }
}
