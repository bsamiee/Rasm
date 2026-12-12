internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Files
internal import Errors
internal import Foundation
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

actor ForegroundGrant {
    // --- [TYPES]

    private struct Journal: ~Copyable {
        let path: FilePath
        let owner: OwnedFileDescriptor

        init(_ path: FilePath, options: FileDescriptor.OpenOptions = []) throws(DomainError<AutomationReason>) {
            self.path = path
            owner = OwnedFileDescriptor(
                try DomainError<AutomationReason>.catching(subject: path.string) {
                    try FileDescriptor.open(path, .readWrite, options: options.union([.create, .append, .closeOnExec]), permissions: .ownerReadWrite)
                })
        }

        consuming func close() -> Result<Void, DomainError<AutomationReason>> {
            let subject = path.string
            return Result(catching: owner.intoRaw().closeTyped).mapError { error in DomainError<AutomationReason>(subject: subject, reason: .system(error)) }
        }

        func record(_ serials: some Collection<ProcessSerial>) throws(DomainError<AutomationReason>) {
            _ = try DomainError<AutomationReason>.catching(subject: path.string) { try serials.map(\.number.littleEndian).withUnsafeBytes { raw in try unsafe owner.descriptor.writeAll(raw) } }
        }

        func add(_ serials: some Collection<ProcessSerial>) -> (failed: [ProcessSerial], outcome: Result<Void, DomainError<AutomationReason>>) {
            switch Result(catching: { () throws(DomainError<AutomationReason>) in try record(serials) }) {
            case .success: ForegroundGrant.change(serials, by: ProcessSerial.addToPermittedFront)
            case .failure(let error): (Array(serials), .failure(error))
            }
        }

        func clear() throws(DomainError<AutomationReason>) {
            let journaled = try DomainError<AutomationReason>.catching(subject: path.string) { try owner.descriptor.readData(fromAbsoluteOffset: 0, length: Int(owner.descriptor.stat().size)) }
            let bytes = journaled.bytes
            let width = MemoryLayout<UInt64>.stride
            let recorded = OrderedSet((0..<(journaled.count / width)).reversed().map { index in ProcessSerial(number: bytes.load(fromByteOffset: index * width, as: UInt64.self, .littleEndian)) })
            let frontmost = Result(catching: ProcessSerial.front)
            let foremost = frontmost[case: \.success].flatMap(\.self)
            let (others, last) = recorded.partitioned { serial in serial == foremost }
            let removed = ForegroundGrant.change(others + last, by: ProcessSerial.removeFromPermittedFront)
            let rewritten = Result { () throws(DomainError<AutomationReason>) in
                try DomainError<AutomationReason>.catching(subject: path.string) { try owner.descriptor.resize(to: 0) }
                try record(removed.failed)
            }
            try ForegroundGrant.outcome(subject: path.string, [frontmost.map { _ in () }.mapError(DomainError<AutomationReason>.init), removed.outcome, rewritten]).get()
        }
    }

    private struct Held: ~Copyable {
        let journal: Journal
        let launches: Task<Void, Never>
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<pid_t>)] = [:]
        var listed: OrderedSet<ProcessSerial> = []
        var joined: [Result<Void, DomainError<AutomationReason>>] = []

        func permits(_ application: NSRunningApplication) -> Bool { !holds.values.contains { hold in hold.excludes(application) && !hold.permitted.contains(application.processIdentifier) } }

        mutating func sync() throws(DomainError<AutomationReason>) {
            let holders = try DomainError<AutomationReason>.catching { try [ProcessSerial.front(), ProcessSerial.keyFocus()].compactMap(\.self) }
            let running = try DomainError<AutomationReason>.catching { try RunningApplication.all { application in application.activationPolicy != .prohibited && permits(application) } }
            let wanted = OrderedSet(holders + running.compactMap { application in ProcessSerial.of(application.process.pid) })
            let added = journal.add(wanted.subtracting(listed))
            let removed = ForegroundGrant.change(listed.subtracting(wanted), by: ProcessSerial.removeFromPermittedFront)
            listed = wanted.subtracting(added.failed).union(removed.failed)
            try ForegroundGrant.outcome(subject: "permitted front list", [added.outcome, removed.outcome]).get()
        }

        mutating func permit(_ process: pid_t) throws(DomainError<AutomationReason>) {
            holds = holds.mapValues { hold in (hold.excludes, hold.permitted.union([process])) }
            try sync()
        }

        mutating func join(_ launch: (application: NSRunningApplication, serial: ProcessSerial)) {
            let joining = OrderedSet([launch.serial]).filter { launched in permits(launch.application) && !listed.contains(launched) }
            let added = journal.add(joining)
            listed.formUnion(joining.subtracting(added.failed))
            joined.append(added.outcome)
        }

        consuming func end() -> Result<Void, DomainError<AutomationReason>> {
            launches.cancel()
            return ForegroundGrant.outcome(subject: journal.path.string, joined + [Result { () throws(DomainError<AutomationReason>) in try journal.clear() }, journal.close()])
        }
    }

    // --- [STATE]

    private let path: FilePath
    private let queue = DispatchSerialQueue(label: String(reflecting: ForegroundGrant.self))
    private let turns = TurnQueue<FilePath>()
    private var held: Held?

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    init(stateDirectory: FilePath) { path = stateDirectory.appending(String(reflecting: Self.self)) }

    // --- [OPERATIONS]

    nonisolated func recover() -> Result<Void, DomainError<AutomationReason>> {
        switch Result(catching: { () throws(DomainError<AutomationReason>) in try Journal(path, options: [.exclusiveLock, .nonBlocking]) }) {
        case .success(let journal): Self.outcome(subject: path.string, [Result { () throws(DomainError<AutomationReason>) in try journal.clear() }, journal.close()])
        case .failure(let error) where error.reason == .system(.wouldBlock): .success(())
        case .failure(let error): .failure(error)
        }
    }

    nonisolated func holding<Value, Failure: Error>(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool, _ body: () async throws(Failure) -> Value
    ) async throws(DomainError<AutomationReason>) -> (value: Result<Value, Failure>, released: DomainError<AutomationReason>?) {
        let holders = try DomainError<AutomationReason>.catching { try [ProcessSerial.frontProcess(), ProcessSerial.keyFocusProcess()] }.compactMap { pid in
            pid.flatMap(NSRunningApplication.init(processIdentifier:))
        }
        let hold: UUID? =
            switch holders.first(where: target) {
            case .some: nil
            case nil: try await acquire(excluding: target)
            }
        let value = await Result { () async throws(Failure) in try await body() }
        let released: DomainError<AutomationReason>? =
            switch hold {
            case let hold?: await release(hold)
            case nil: nil
            }
        return (value, released)
    }

    func permit(_ process: pid_t) throws(DomainError<AutomationReason>) { try held?.permit(process) }

    private func join(_ launch: (application: NSRunningApplication, serial: ProcessSerial)) { held?.join(launch) }

    private func acquire(excluding target: @escaping @Sendable (NSRunningApplication) -> Bool) async throws(DomainError<AutomationReason>) -> UUID {
        try await turns.perform(for: path, cancelled: DomainError<AutomationReason>(subject: path.string, reason: .cancelled)) { () async throws(DomainError<AutomationReason>) -> UUID in
            let hold = UUID()
            held =
                switch held.take() {
                case let existing?: existing
                case nil: try await open()
                }
            held?.holds[hold] = (target, [])
            return switch Result(catching: { () throws(DomainError<AutomationReason>) in try held?.sync() }) {
            case .success: hold
            case .failure(let error): throw DomainError<AutomationReason>.joined([error, release(hold)], subject: "permitted front list") ?? error
            }
        }
    }

    private func open() async throws(DomainError<AutomationReason>) -> Held {
        let journal = try Journal(path)
        let refusal: DomainError<AutomationReason>? =
            switch await Result(catching: { () async throws(DomainError<AutomationReason>) -> Int in
                try await DomainError<AutomationReason>.catching(subject: path.string, as: { error in error == .canceled ? .cancelled : .system(error) }) { () async throws(Errno) in
                    try await journal.owner.descriptor.lock(.exclusive)
                }
                try DomainError<AutomationReason>.catching(subject: path.string, as: { _ in .cancelled }) { try Task.checkCancellation() }
                try journal.clear()
                return try DomainError<AutomationReason>.catching { try ProcessSerial.permittedFrontCount() }
            }) {
            case .success(0): nil
            case .success(let entries): DomainError<AutomationReason>(subject: "permitted front list", reason: .frontListHeld(entries: entries))
            case .failure(let error): error
            }
        return switch refusal {
        case nil:
            Held(
                journal: journal,
                launches: Task {
                    await NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.willLaunchApplicationNotification).compactMap {
                        notification -> (application: NSRunningApplication, serial: ProcessSerial)? in
                        (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication).flatMap { application in
                            ProcessSerial.fromLaunchNotification(notification.userInfo).map { serial in (application, serial) }
                        }
                    }.reduce(into: ()) { @Sendable _, launch in await self.join(launch) }
                })
        case let refusal?: throw DomainError<AutomationReason>.joined([refusal, journal.close().error], subject: "permitted front list") ?? refusal
        }
    }

    private func release(_ hold: UUID) -> DomainError<AutomationReason>? {
        held?.holds[hold] = nil
        return switch held?.holds {
        case .some(let holds) where holds.isEmpty: held.take()?.end().error
        case .some: Result { () throws(DomainError<AutomationReason>) in try held?.sync() }.error
        case nil: nil
        }
    }

    private static func change(
        _ serials: some Sequence<ProcessSerial>, by edit: (ProcessSerial) -> () throws(DomainError<WindowServerReason>) -> Void
    ) -> (failed: [ProcessSerial], outcome: Result<Void, DomainError<AutomationReason>>) {
        let attempts = serials.map { serial in (serial: serial, outcome: Result(catching: edit(serial)).mapError(DomainError<AutomationReason>.init)) }
        return (attempts.filter { attempt in attempt.outcome.error != nil }.map(\.serial), outcome(subject: "permitted front list", attempts.map(\.outcome)))
    }

    private static func outcome(subject: String, _ outcomes: [Result<Void, DomainError<AutomationReason>>]) -> Result<Void, DomainError<AutomationReason>> {
        DomainError<AutomationReason>.joined(outcomes.map(\.error), subject: subject).map(Result.failure) ?? .success(())
    }
}
