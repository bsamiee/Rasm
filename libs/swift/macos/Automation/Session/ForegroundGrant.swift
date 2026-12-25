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
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct ForegroundConsent: Sendable { fileprivate init() {} }

struct PermittedFront: Sendable {
    static let system = Self(
        listed: ProcessSerial.permittedFront, add: { serial throws(WindowServerError) in try serial.addToPermittedFront() },
        remove: { serial throws(WindowServerError) in try serial.removeFromPermittedFront() })

    let listed: @Sendable () throws(WindowServerError) -> [ProcessSerial]
    let add: @Sendable (ProcessSerial) throws(WindowServerError) -> Void
    let remove: @Sendable (ProcessSerial) throws(WindowServerError) -> Void

    func replace(with wanted: OrderedSet<ProcessSerial>) throws(AutomationError) {
        let present = OrderedSet(try Result(catching: listed).mapError(AutomationError.init).get())
        try AutomationError.withCleanup { () throws(AutomationError) in
            try Self.change(wanted.subtracting(present), by: add)
        } cleanup: { () throws(AutomationError) in
            try Self.change(present.subtracting(wanted), by: remove)
        }
    }

    func insert(_ serial: ProcessSerial) throws(AutomationError) { try Self.change([serial], by: add) }

    func clear() throws(AutomationError) {
        let front = Result(catching: ProcessSerial.front)[case: \.success].flatMap(\.self)
        let (others, last) = try Result(catching: listed).mapError(AutomationError.init).get().partitioned { serial in serial == front }
        try Self.change(others + last, by: remove)
        switch try Result(catching: listed).mapError(AutomationError.init).get().count {
        case 0: ()
        case let entries: throw .frontListHeld(entries: entries)
        }
    }

    private static func change(_ serials: some Sequence<ProcessSerial>, by edit: (ProcessSerial) throws(WindowServerError) -> Void) throws(AutomationError) {
        _ = try serials.mapCollectingErrors { serial throws(AutomationError) in
            do throws(WindowServerError) { try edit(serial) } catch where error[case: \.windowServer]?.code.rawValue == Int32(procNotFound) {} catch { throw AutomationError(error) }
        }
    }
}

@MemberwiseInit actor ForegroundGrant {
    private struct Held: ~Copyable {
        let list: PermittedFront
        let lock: OwnedFileDescriptor
        let launching: any NSObjectProtocol
        let running: NSKeyValueObservation
        let joining: Task<Void, Never>
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<pid_t>)] = [:]
        var failures: [AutomationError?] = []

        func permits(_ application: NSRunningApplication) -> Bool { !holds.values.contains { hold in hold.excludes(application) && !hold.permitted.contains(application.processIdentifier) } }

        func sync() throws(AutomationError) {
            let holders = try AutomationError.catching { try [ProcessSerial.front(), ProcessSerial.keyFocus()].compactMap(\.self) }
            let running = try AutomationError.catching { try RunningApplication.all { application in application.activationPolicy != .prohibited && permits(application) } }
            try list.replace(with: OrderedSet(holders + running.compactMap { application in ProcessSerial.of(application.process.pid) }))
        }

        mutating func permit(_ process: pid_t) throws(AutomationError) {
            holds = holds.mapValues { hold in (hold.excludes, hold.permitted.union([process])) }
            try sync()
        }

        mutating func join(_ launch: (application: NSRunningApplication, serial: ProcessSerial)?) {
            failures.append(
                ForegroundGrant.failure(of: { () throws(AutomationError) in
                    switch launch {
                    case let launch? where permits(launch.application): try list.insert(launch.serial)
                    case .some: ()
                    case nil: try sync()
                    }
                }))
        }

        consuming func end() -> AutomationError? {
            let (list, failures) = (list, failures)
            joining.cancel()
            running.invalidate()
            NSWorkspace.shared.notificationCenter.removeObserver(launching)
            let cleared = ForegroundGrant.failure(of: list.clear)
            do throws(Errno) { try lock.close() } catch { return AutomationError(failures + [cleared, .system(error)]) }
            return AutomationError(failures + [cleared])
        }
    }

    @Init(default: URL.applicationSupportDirectory.appending(component: String(reflecting: ForegroundGrant.self)).filePath, label: "lockedAt") let path: FilePath
    let limit: Duration
    @Init(default: ContinuousClock()) let clock: any Clock<Duration>
    @Init(default: PermittedFront.system) let list: PermittedFront
    private let queue = DispatchSerialQueue(label: String(reflecting: ForegroundGrant.self))
    private let acquiring = AsyncLock()
    @Init(.ignore) private var held: Held? = nil

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    // --- [RECOVERY]

    nonisolated func recover() throws(AutomationError) {
        let lock = try opened()
        let isFree = try AutomationError.catching(lock.descriptor.tryLock(.exclusive), as: AutomationError.system)
        switch isFree {
        case true: try list.clear()
        case false: ()
        }
    }

    // --- [HOLDS]

    nonisolated func holding<Value, Failure: Error>(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool, _ body: () async throws(Failure) -> Value
    ) async throws(AutomationError) -> (value: Result<Value, Failure>, released: AutomationError?) {
        let holders = try AutomationError.catching { try [ProcessSerial.frontProcess(), ProcessSerial.keyFocusProcess()] }.compactMap { pid in
            pid.flatMap(NSRunningApplication.init(processIdentifier:))
        }
        switch holders.first(where: target) {
        case .some: return (await Result { () async throws(Failure) in try await body() }, nil)
        case nil:
            let hold = try await acquire(excluding: target)
            async let _ = expire(hold)
            let value = await Result { () async throws(Failure) in try await body() }
            return (value, await release(hold))
        }
    }

    func permit(_ process: pid_t, _: ForegroundConsent) throws(AutomationError) { try held?.permit(process) }

    private func acquire(excluding target: @escaping @Sendable (NSRunningApplication) -> Bool) async throws(AutomationError) -> UUID {
        try await acquiring.withLock { () async throws(AutomationError) -> UUID in
            let hold = UUID()
            held =
                switch held.take() {
                case let existing?: existing
                case nil: try await open()
                }
            held?.holds[hold] = (target, [])
            do throws(AutomationError) { try held?.sync() } catch { throw error.adding([release(hold)]) }
            return hold
        }
    }

    private nonisolated func opened() throws(AutomationError) -> OwnedFileDescriptor {
        OwnedFileDescriptor(try AutomationError.catching { try FileDescriptor.open(path, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite) })
    }

    private func open() async throws(AutomationError) -> Held {
        let lock = try opened()
        do throws(Errno) { try await lock.descriptor.lock(.exclusive) } catch { throw error == .canceled ? .cancelled : .system(error) }
        try AutomationError.checkCancellation()
        try list.clear()
        let (launches, launched) = AsyncStream<(application: NSRunningApplication, serial: ProcessSerial)?>.makeStream()
        let launching = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: nil) { notification in
            let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            launched.yield(application.flatMap { application in ProcessSerial.fromLaunchNotification(notification.userInfo).map { serial in (application, serial) } })
        }
        return Held(
            list: list, lock: lock, launching: launching, running: NSWorkspace.shared.observe(\.runningApplications) { _, _ in launched.yield(nil) },
            joining: Task { await launches.forEach { launch in self.join(launch) } })
    }

    private func join(_ launch: (application: NSRunningApplication, serial: ProcessSerial)?) { held?.join(launch) }

    private func expire(_ hold: UUID) async {
        do { try await clock.sleep(for: limit) } catch { return }
        let logger = Logger(label: String(reflecting: Self.self))
        logger.notice("a foreground hold reached its limit", metadata: ["limit": "\(limit)"])
        switch release(hold) {
        case let failure?: logger.error("a foreground hold was not released cleanly", error: failure)
        case nil: ()
        }
    }

    private func release(_ hold: UUID) -> AutomationError? {
        held?.holds[hold] = nil
        switch held?.holds.count {
        case 0?: return held.take()?.end()
        case .some: return Self.failure(of: { () throws(AutomationError) in try held?.sync() })
        case nil: return nil
        }
    }

    private static func failure(of body: () throws(AutomationError) -> Void) -> AutomationError? {
        do throws(AutomationError) {
            try body()
            return nil
        } catch { return error }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionPolicy { var foreground: ForegroundConsent? { observations.contains(.foreground) ? ForegroundConsent() : nil } }

extension ApplicationSession {
    public func activate(clock: some Clock<Duration> = SuspendingClock()) async throws(AutomationError) -> ActivationState { try await activate(ForegroundConsent(), clock: clock) }
}
