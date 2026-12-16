internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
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

        init(_ path: FilePath, options: FileDescriptor.OpenOptions = []) throws(AutomationError) {
            self.path = path
            owner = OwnedFileDescriptor(
                try AutomationError.system { try FileDescriptor.open(path, .readWrite, options: options.union([.create, .append, .closeOnExec]), permissions: .ownerReadWrite) })
        }

        consuming func close() -> Result<Void, AutomationError> { Result(catching: owner.intoRaw().closeTyped).mapError { error in AutomationError(.system(error)) } }

        func record(_ serials: some Collection<ProcessSerial>) throws(AutomationError) {
            _ = try AutomationError.system { try serials.map(\.number.littleEndian).withUnsafeBytes { raw in try unsafe owner.descriptor.writeAll(raw) } }
        }

        func add(_ serials: some Collection<ProcessSerial>) -> (failed: [ProcessSerial], outcome: Result<Void, AutomationError>) {
            switch Result(catching: { () throws(AutomationError) in try record(serials) }) {
            case .success: ForegroundGrant.change(serials, by: ProcessSerial.addToPermittedFront)
            case .failure(let error): (Array(serials), .failure(error))
            }
        }

        func clear() throws(AutomationError) {
            let journaled = try AutomationError.catching(as: AutomationError.Reason.system) { () throws(Errno) in
                try owner.descriptor.readData(fromAbsoluteOffset: 0, length: Int(owner.descriptor.stat().size))
            }
            let bytes = journaled.bytes
            let width = MemoryLayout<UInt64>.stride
            let recorded = OrderedSet((0..<(journaled.count / width)).reversed().map { index in ProcessSerial(number: bytes.load(fromByteOffset: index * width, as: UInt64.self, .littleEndian)) })
            let frontmost = Result(catching: ProcessSerial.front)
            let foremost = frontmost[case: \.success].flatMap(\.self)
            let (others, last) = recorded.partitioned { serial in serial == foremost }
            let removed = ForegroundGrant.change(others + last, by: ProcessSerial.removeFromPermittedFront)
            let rewritten = Result { () throws(AutomationError) in
                try AutomationError.system { try owner.descriptor.resize(to: 0) }
                try record(removed.failed)
            }
            try ForegroundGrant.outcome([frontmost.map { _ in () }.mapError(AutomationError.init), removed.outcome, rewritten]).get()
        }
    }

    private struct Held: ~Copyable {
        let journal: Journal
        let launches: Task<Void, Never>
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<pid_t>)] = [:]
        var listed: OrderedSet<ProcessSerial> = []
        var joined: [Result<Void, AutomationError>] = []

        func permits(_ application: NSRunningApplication) -> Bool { !holds.values.contains { hold in hold.excludes(application) && !hold.permitted.contains(application.processIdentifier) } }

        mutating func sync() throws(AutomationError) {
            let holders = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try [ProcessSerial.front(), ProcessSerial.keyFocus()].compactMap(\.self) }
            let running = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(ApplicationError) in
                try RunningApplication.all { application in application.activationPolicy != .prohibited && permits(application) }
            }
            let wanted = OrderedSet(holders + running.compactMap { application in ProcessSerial.of(application.process.pid) })
            let added = journal.add(wanted.subtracting(listed))
            let removed = ForegroundGrant.change(listed.subtracting(wanted), by: ProcessSerial.removeFromPermittedFront)
            listed = wanted.subtracting(added.failed).union(removed.failed)
            try ForegroundGrant.outcome([added.outcome, removed.outcome]).get()
        }

        mutating func permit(_ process: pid_t) throws(AutomationError) {
            holds = holds.mapValues { hold in (hold.excludes, hold.permitted.union([process])) }
            try sync()
        }

        mutating func join(_ launch: (application: NSRunningApplication, serial: ProcessSerial)) {
            let joining = OrderedSet([launch.serial]).filter { launched in permits(launch.application) && !listed.contains(launched) }
            let added = journal.add(joining)
            listed.formUnion(joining.subtracting(added.failed))
            joined.append(added.outcome)
        }

        consuming func end() -> Result<Void, AutomationError> {
            launches.cancel()
            return ForegroundGrant.outcome(joined + [Result { () throws(AutomationError) in try journal.clear() }, journal.close()])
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

    nonisolated func recover() -> Result<Void, AutomationError> {
        switch Result(catching: { () throws(AutomationError) in try Journal(path, options: [.exclusiveLock, .nonBlocking]) }) {
        case .success(let journal): Self.outcome([Result { () throws(AutomationError) in try journal.clear() }, journal.close()])
        case .failure(let error) where error.reason == .system(.wouldBlock): .success(())
        case .failure(let error): .failure(error)
        }
    }

    nonisolated func holding<Value, Failure: Error>(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool, _ body: () async throws(Failure) -> Value
    ) async throws(AutomationError) -> (value: Result<Value, Failure>, released: AutomationError?) {
        let holders = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try [ProcessSerial.frontProcess(), ProcessSerial.keyFocusProcess()] }.compactMap {
            pid in pid.flatMap(NSRunningApplication.init(processIdentifier:))
        }
        let hold: UUID? =
            switch holders.first(where: target) {
            case .some: nil
            case nil: try await acquire(excluding: target)
            }
        let value = await Result { () async throws(Failure) in try await body() }
        let released: AutomationError? =
            switch hold {
            case let hold?: await release(hold)
            case nil: nil
            }
        return (value, released)
    }

    func permit(_ process: pid_t) throws(AutomationError) { try held?.permit(process) }

    private func join(_ launch: (application: NSRunningApplication, serial: ProcessSerial)) { held?.join(launch) }

    private func acquire(excluding target: @escaping @Sendable (NSRunningApplication) -> Bool) async throws(AutomationError) -> UUID {
        try await turns.perform(for: path, cancelled: AutomationError(.cancelled)) { () async throws(AutomationError) -> UUID in
            let hold = UUID()
            held =
                switch held.take() {
                case let existing?: existing
                case nil: try await open()
                }
            held?.holds[hold] = (target, [])
            return switch Result(catching: { () throws(AutomationError) in try held?.sync() }) {
            case .success: hold
            case .failure(let error): throw AutomationError.joined([error, release(hold)]) ?? error
            }
        }
    }

    private func open() async throws(AutomationError) -> Held {
        let journal = try Journal(path)
        let refusal: AutomationError? =
            switch await Result(catching: { () async throws(AutomationError) -> Int in
                try await AutomationError.catching(as: { error in error == .canceled ? .cancelled : .system(error) }, { () async throws(Errno) in try await journal.owner.descriptor.lock(.exclusive) })
                try AutomationError.checkCancellation()
                try journal.clear()
                return try AutomationError.catching(as: AutomationError.Reason.init, ProcessSerial.permittedFrontCount)
            }) {
            case .success(0): nil
            case .success(let entries): AutomationError(.frontListHeld(entries: entries))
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
                    }.forEach { launch in self.join(launch) }
                })
        case let refusal?:
            let closeFailure: AutomationError? =
                switch journal.close() {
                case .success: nil
                case .failure(let error): error
                }
            throw AutomationError.joined([refusal, closeFailure]) ?? refusal
        }
    }

    private func release(_ hold: UUID) -> AutomationError? {
        held?.holds[hold] = nil
        return switch held?.holds {
        case .some(let holds) where holds.isEmpty:
            switch held.take()?.end() {
            case .failure(let error)?: error
            case .success?, nil: nil
            }
        case .some:
            switch Result(catching: { () throws(AutomationError) in try held?.sync() }) {
            case .success: nil
            case .failure(let error): error
            }
        case nil: nil
        }
    }

    private static func change(
        _ serials: some Sequence<ProcessSerial>, by edit: (ProcessSerial) -> () throws(WindowServerError) -> Void
    ) -> (failed: [ProcessSerial], outcome: Result<Void, AutomationError>) {
        let attempts = serials.map { serial in (serial: serial, outcome: Result(catching: edit(serial)).mapError(AutomationError.init)) }
        let failed = attempts.compactMap { attempt -> ProcessSerial? in
            switch attempt.outcome {
            case .success: nil
            case .failure: attempt.serial
            }
        }
        return (failed, outcome(attempts.map(\.outcome)))
    }

    private static func outcome(_ outcomes: [Result<Void, AutomationError>]) -> Result<Void, AutomationError> {
        let failures: [AutomationError?] = outcomes.map { result in
            switch result {
            case .success: nil
            case .failure(let error): error
            }
        }
        return AutomationError.joined(failures).map(Result.failure) ?? .success(())
    }
}
