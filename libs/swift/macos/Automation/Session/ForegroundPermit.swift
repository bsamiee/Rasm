internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import Desktop
internal import Dispatch
internal import Encoding
internal import Files
internal import Foundation
internal import Logging
internal import MemberwiseInit
internal import OrderedCollections
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit actor ForegroundPermit {
    private struct Held: ~Copyable {
        let list: PermittedFrontList
        let lock: OwnedFileDescriptor
        let stopObserving: @MainActor @Sendable () -> Void
        let joining: Task<Void, Never>
        var applications: [NSRunningApplication]
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<RunningApplication>, failures: [AutomationError])] = [:]

        func permits(_ application: NSRunningApplication) -> Bool { holds.values.allSatisfy { hold in !hold.excludes(application) || hold.permitted.contains { $0.matches(application) } } }

        func sync() throws(AutomationError) {
            let permitted = applications.compactMap { application -> ProcessSerial? in
                let pid = application.processIdentifier
                let candidate = pid > 0 && application.activationPolicy != .prohibited && !application.isTerminated && permits(application)
                return candidate ? ProcessSerial.of(pid).flatMap { NSRunningApplication(processIdentifier: pid)?.isEqual(application) == true ? $0 : nil } : nil
            }
            try list.replace(with: list.holders.union(permitted))
        }

        mutating func permit(_ instances: [RunningApplication]) throws(AutomationError) {
            try AutomationError.catching { try instances.forEach { instance throws(ApplicationError) in try instance.requireLive() } }
            holds.keys.forEach { id in holds[id]?.permitted.formUnion(instances) }
            try sync()
        }

        mutating func record(_ failure: AutomationError) { holds.keys.forEach { id in holds[id]?.failures.append(failure) } }

        nonisolated(nonsending) consuming func end() async -> AutomationError? {
            joining.cancel()
            await stopObserving()
            await joining.value
            return list.clear(holding: lock)
        }
    }

    @Init(default: FilePath(URL.applicationSupportDirectory.appending(component: String(reflecting: ForegroundPermit.self)).path(percentEncoded: false)), label: "lockedAt") let path: FilePath
    let limit: Duration
    @Init(default: ContinuousClock()) let clock: any Clock<Duration>
    @Init(default: PermittedFrontList.system) let list: PermittedFrontList
    private let queue = DispatchSerialQueue(label: String(reflecting: ForegroundPermit.self))
    private let acquiring = AsyncLock()
    @Init(.ignore) private var held: Held? = nil

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [RECOVERY]

    nonisolated func recover() throws(AutomationError) {
        let failure: AutomationError? =
            switch try AutomationError.catching({ try OwnedFileDescriptor.tryOpenLocked(at: path) }) {
            case nil: nil
            case let lock?: list.clear(holding: lock)
            }
        try failure?.raise()
    }

    // --- [HOLDS]

    nonisolated func holding<Value, Failure: Error>(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool, requiring admission: @Sendable () throws(AutomationError) -> Void = AutomationError.checkCancellation,
        _ body: () async throws(Failure) -> Value
    ) async throws(AutomationError) -> (value: Result<Value, Failure>, released: AutomationError?) {
        try admission()
        let holders = try AutomationError.catching { try list.holders.compactMap { serial in try list.application(serial) } }
        let timer = try await holders.contains(where: target) ? nil : acquire(excluding: target, requiring: admission)
        let outcome = await withTaskCancellationHandler {
            defer { timer?.cancel() }
            return await Result { () async throws(AutomationError) in
                try admission()
                return await Result(catching: body)
            }
        } onCancel: {
            timer?.cancel()
        }
        let released = await timer?.value
        return (try outcome.mapError { $0.adding([released]) }.get(), released)
    }

    func permit(_ instances: [RunningApplication], with consent: ForegroundConsent?) throws(AutomationError) { try held?.permit(consent == nil ? [] : instances) }

    private func acquire(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool, requiring admission: @Sendable () throws(AutomationError) -> Void
    ) async throws(AutomationError) -> Task<AutomationError?, Never> {
        try await acquiring.withLock { () async throws(AutomationError) -> Task<AutomationError?, Never> in
            try admission()
            let hold = UUID()
            held =
                switch held.take() {
                case let current?: current
                case nil: try await open(requiring: admission)
                }
            held?.holds[hold] = (target, [], [])
            do throws(AutomationError) { try held?.sync() } catch { throw error.adding([await release(hold)]) }
            return Task.immediate { await self.releaseOnExpiryOrCancellation(hold) }
        }
    }

    private func open(requiring admission: @Sendable () throws(AutomationError) -> Void) async throws(AutomationError) -> Held {
        let lock = try await AutomationError.catching { try await OwnedFileDescriptor.openLocked(at: path) }
        do throws(AutomationError) {
            try admission()
            let (launches, launched) = AsyncStream<(application: NSRunningApplication, serial: ProcessSerial)?>.makeStream()
            let (stopObserving, applications) = await MainActor.run { [list] in (list.observe(launched), list.running()) }
            do throws(AutomationError) {
                try admission()
                try list.clear()
            } catch {
                await stopObserving()
                throw error
            }
            return Held(list: list, lock: lock, stopObserving: stopObserving, joining: Task { await launches.forEach { launch in await self.join(launch) } }, applications: applications)
        } catch let refusal {
            do throws(Errno) { try lock.close() } catch { throw refusal.adding([.system(error)]) }
            throw refusal
        }
    }

    private func join(_ launch: (application: NSRunningApplication, serial: ProcessSerial)?) async {
        do throws(AutomationError) {
            try AutomationError.checkCancellation()
            switch launch {
            case let launch?: try list.insert([launch].filter { entry in !entry.application.isTerminated && held?.permits(entry.application) == true }.map(\.serial))
            case nil:
                let applications = await list.running()
                try AutomationError.checkCancellation()
                held?.applications = applications
                try held?.sync()
            }
        } catch .cancelled { return } catch { held?.record(error) }
    }

    private func releaseOnExpiryOrCancellation(_ hold: UUID) async -> AutomationError? {
        do { try await clock.sleep(for: limit) } catch { return await release(hold) }
        let failure = await release(hold)
        Logger(label: String(reflecting: Self.self)).log(level: failure == nil ? .notice : .error, "a foreground hold reached its limit", error: failure, metadata: ["limit": "\(limit)"])
        return failure
    }

    private func release(_ hold: UUID) async -> AutomationError? {
        switch held?.holds.removeValue(forKey: hold) {
        case nil: return nil
        case let removed?:
            let settled = held?.holds.isEmpty == true ? await held.take()?.end() : AutomationError.failure { () throws(AutomationError) in try held?.sync() }
            return AutomationError(removed.failures.map(Optional.some) + [settled])
        }
    }
}

struct ForegroundConsent: Equatable, Sendable { fileprivate init() {} }

struct PermittedFrontList: Sendable {
    static let system = Self(
        front: ProcessSerial.front, keyFocus: ProcessSerial.keyFocus,
        application: { serial throws(WindowServerError) in
            let owner = try serial.owner()
            let app = owner.flatMap { NSRunningApplication(processIdentifier: $0.process) }
            let current = try serial.owner()
            return owner?.process == current?.process && owner?.version == current?.version && app?.isTerminated == false ? app : nil
        }, listed: ProcessSerial.permittedFront, add: { serial throws(WindowServerError) in try serial.setPermittedFront(true) },
        remove: { serial throws(WindowServerError) in try serial.setPermittedFront(false) }, running: { @MainActor in RunningApplication.listed }, observe: Self.observingWorkspace)

    let front: @Sendable () throws(WindowServerError) -> ProcessSerial?
    let keyFocus: @Sendable () throws(WindowServerError) -> ProcessSerial?
    let application: @Sendable (ProcessSerial) throws(WindowServerError) -> NSRunningApplication?
    let listed: @Sendable () throws(WindowServerError) -> [ProcessSerial]
    let add: @Sendable (ProcessSerial) throws(WindowServerError) -> Void
    let remove: @Sendable (ProcessSerial) throws(WindowServerError) -> Void
    let running: @MainActor @Sendable () -> [NSRunningApplication]
    let observe: @MainActor @Sendable (AsyncStream<(application: NSRunningApplication, serial: ProcessSerial)?>.Continuation) -> @MainActor @Sendable () -> Void

    var holders: OrderedSet<ProcessSerial> { get throws(AutomationError) { try AutomationError.catching { OrderedSet(try [front(), keyFocus()].compactMap(\.self)) } } }

    func replace(with wanted: OrderedSet<ProcessSerial>) throws(AutomationError) {
        let present = OrderedSet(try AutomationError.catching(listed))
        try AutomationError.withCleanup { () throws(AutomationError) in
            try insert(wanted.subtracting(present))
        } cleanup: { () throws(AutomationError) in
            try Self.change(present.subtracting(wanted), by: remove)
        }
    }

    func insert(_ serials: some Sequence<ProcessSerial>) throws(AutomationError) { try Self.change(serials, by: add) }

    fileprivate func clear(holding lock: consuming OwnedFileDescriptor) -> AutomationError? {
        let cleared = AutomationError.failure(of: clear)
        do throws(Errno) { try lock.close() } catch { return AutomationError([cleared, .system(error)]) }
        return cleared
    }

    func clear() throws(AutomationError) {
        let current = Result(catching: front).mapError(AutomationError.init)
        let (others, last) = try AutomationError.catching(listed).partitioned { serial in serial == current.success.flatMap(\.self) }
        try AutomationError.withCleanup { () throws(AutomationError) in
            _ = try AutomationError.combine(current, Result { () throws(AutomationError) in try Self.change(others + last, by: remove) })
        } cleanup: { () throws(AutomationError) in
            let entries = try AutomationError.catching(listed).count
            try AutomationError.require(entries == 0, .frontListHeld(entries: entries))
        }
    }

    private static func change(_ serials: some Sequence<ProcessSerial>, by edit: (ProcessSerial) throws(WindowServerError) -> Void) throws(AutomationError) {
        _ = try serials.mapCollectingErrors { serial throws(AutomationError) in
            let departed = Int32(procNotFound)
            do throws(WindowServerError) { try edit(serial) } catch { try AutomationError.require(error[case: \.windowServer]?.code.rawValue == departed, AutomationError(error)) }
        }
    }

    @MainActor private static func observingWorkspace(_ launched: AsyncStream<(application: NSRunningApplication, serial: ProcessSerial)?>.Continuation) -> @MainActor @Sendable () -> Void {
        let (workspace, center) = (NSWorkspace.shared, NSWorkspace.shared.notificationCenter)
        let launching = center.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: nil) { notification in
            let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            launched.yield(application.flatMap { application in ProcessSerial.fromLaunchNotification(notification.userInfo).map { serial in (application, serial) } })
        }
        let running = workspace.observe(\.runningApplications) { _, _ in launched.yield(nil) }
        return {
            running.invalidate()
            center.removeObserver(launching)
            launched.finish()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionPolicy { var foreground: ForegroundConsent? { observations.contains(.foreground) ? ForegroundConsent() : nil } }

extension RunningApplication { func matches(_ candidate: NSRunningApplication) -> Bool { application.isEqual(candidate) && isAlive } }

extension ApplicationSession {
    public func activate<C: Clock<Duration>>(clock: C = SuspendingClock(), until end: C.Instant? = nil) async throws(AutomationError) -> ActivationState {
        try await activate(ForegroundConsent(), clock: clock, until: end)
    }
}
