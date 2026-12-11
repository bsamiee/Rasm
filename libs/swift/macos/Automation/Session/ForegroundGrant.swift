internal import AppKit
internal import Applications
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Files
package import Errors
internal import Foundation
internal import OrderedCollections
internal import Processes
package import System
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

package actor ForegroundGrant {
    // --- [TYPES]

    private struct Journal: ~Copyable {
        let path: FilePath
        private let owner: OwnedFileDescriptor

        var descriptor: FileDescriptor { owner.descriptor }

        init(path: FilePath, options: FileDescriptor.OpenOptions = []) throws(DomainError<AutomationReason>) {
            self.path = path
            do {
                owner = OwnedFileDescriptor(
                    try FileDescriptor.open(
                        path,
                        .readWrite,
                        options: options.union([.create, .append, .closeOnExec]),
                        permissions: .ownerReadWrite,
                    )
                )
            } catch {
                throw DomainError<AutomationReason>(subject: path.string, cause: error)
            }
        }

        consuming func close() -> Result<Void, DomainError<AutomationReason>> {
            let subject = path.string
            do throws(Errno) {
                try owner.close()
                return .success(())
            } catch {
                return .failure(DomainError<AutomationReason>(subject: subject, reason: .system(error)))
            }
        }

        func add(_ serials: some Collection<ProcessSerial>) -> (added: [ProcessSerial], result: Result<Void, DomainError<AutomationReason>>) {
            do throws(DomainError<AutomationReason>) {
                try append(serials)
            } catch {
                return ([], .failure(error))
            }
            var added: [ProcessSerial] = []
            for serial in serials {
                do throws(DomainError<WindowServerReason>) {
                    try serial.addToPermittedFront()
                    added.append(serial)
                } catch {
                    return (added, .failure(DomainError<AutomationReason>(error)))
                }
            }
            return (added, .success(()))
        }

        static func remove(_ serials: some Collection<ProcessSerial>) -> (kept: [ProcessSerial], removed: Result<Void, DomainError<AutomationReason>>) {
            let outcomes = serials.map { serial in
                (serial: serial, result: Result { () throws(DomainError<WindowServerReason>) in try serial.removeFromPermittedFront() })
            }
            let failures: [(serial: ProcessSerial, error: DomainError<AutomationReason>)] = outcomes.compactMap { serial, result in
                switch result {
                    case .success: nil
                    case .failure(let error): (serial, DomainError<AutomationReason>(error))
                }
            }
            return (failures.map(\.serial), ForegroundGrant.outcome(failures.map(\.error), subject: "permitted front list"))
        }

        func append(_ serials: some Collection<ProcessSerial>) throws(DomainError<AutomationReason>) {
            guard !serials.isEmpty else { return }
            let journaled = serials.map(\.number.littleEndian).withUnsafeBytes { raw in unsafe Data(raw) }
            do {
                _ = try descriptor.writeAll(journaled)
            } catch {
                throw DomainError<AutomationReason>(subject: path.string, cause: error)
            }
        }

        func clear() throws(DomainError<AutomationReason>) {
            let journaled =
                switch Result(catching: { () throws(Errno) in
                    try descriptor.readData(fromAbsoluteOffset: 0, length: Int(descriptor.stat().size))
                }) {
                    case .success(let data): data
                    case .failure(let error): throw DomainError<AutomationReason>(subject: path.string, reason: .system(error))
                }
            let stride = MemoryLayout<UInt64>.stride
            let bytes = journaled.bytes
            let recorded: [ProcessSerial] = (0..<(journaled.count / stride)).map { index in
                ProcessSerial(number: bytes.load(fromByteOffset: index * stride, as: UInt64.self, .littleEndian))
            }
            let serials = OrderedSet(recorded.reversed())
            let front = Result { () throws(DomainError<WindowServerReason>) in try ProcessSerial.front() }
            let last: ProcessSerial? =
                switch front {
                    case .success(let serial): serial
                    case .failure: nil
                }
            let ordered = serials.filter { $0 != last }.union(serials.filter { $0 == last })
            let removal = Self.remove(ordered)
            let rewritten = Result { () throws(DomainError<AutomationReason>) in
                do {
                    try descriptor.resize(to: 0)
                } catch {
                    throw DomainError<AutomationReason>(subject: path.string, cause: error)
                }
                try append(removal.kept)
            }
            let failures: [DomainError<AutomationReason>] = [
                front.map { _ in () }.mapError(DomainError<AutomationReason>.init),
                removal.removed,
                rewritten,
            ].compactMap { outcome in
                switch outcome {
                    case .success: nil
                    case .failure(let error): error
                }
            }
            try ForegroundGrant.outcome(failures, subject: path.string).get()
        }
    }

    private struct Held: ~Copyable {
        let id: UUID
        let journal: Journal
        let launches: any NSObjectProtocol
        var holds: [UUID: (excludes: @Sendable (NSRunningApplication) -> Bool, permitted: Set<pid_t>)] = [:]
        var listed: OrderedSet<ProcessSerial> = []
        var joinFailures: [DomainError<AutomationReason>] = []

        func permits(_ application: NSRunningApplication) -> Bool {
            !holds.values.contains { hold in hold.excludes(application) && !hold.permitted.contains(application.processIdentifier) }
        }

        mutating func sync() throws(DomainError<AutomationReason>) {
            let holders = try DomainError<AutomationReason>.mapping([ProcessSerial.front(), ProcessSerial.keyFocus()].compactMap(\.self))
            let apps =
                switch Result(catching: { () throws(DomainError<ApplicationReason>) in
                    try RunningApplication.all { application in application.activationPolicy != .prohibited && permits(application) }
                }) {
                    case .success(let applications): applications
                    case .failure(let error): throw DomainError<AutomationReason>(error)
                }
            let wanted = OrderedSet(holders + apps.compactMap { application in ProcessSerial(process: application.process.pid) })
            let removed = listed.subtracting(wanted)
            let added = journal.add(wanted.subtracting(listed))
            listed.formUnion(added.added)
            try added.result.get()
            let removal = Journal.remove(removed)
            listed.subtract(removed.subtracting(removal.kept))
            try removal.removed.get()
        }
    }

    // --- [STATE]

    private let path: FilePath
    private let queue = DispatchSerialQueue(label: String(reflecting: ForegroundGrant.self))
    private let turns = TurnQueue<FilePath>()
    private var held: Held?

    package nonisolated var unownedExecutor: UnownedSerialExecutor {
        unsafe queue.asUnownedSerialExecutor()
    }

    package init(stateDirectory: FilePath) {
        path = Self.journalPath(in: stateDirectory)
    }

    private static func journalPath(in directory: FilePath) -> FilePath {
        directory.appending(String(reflecting: Self.self))
    }

    // --- [OPERATIONS]

    package static func recover(stateDirectory: FilePath) throws(DomainError<AutomationReason>) {
        let path = journalPath(in: stateDirectory)
        let opened: Journal? =
            switch Result(catching: { () throws(DomainError<AutomationReason>) in try Journal(path: path, options: [.exclusiveLock, .nonBlocking]) }) {
                case .success(let journal): journal
                case .failure(let error) where error.reason == .system(.wouldBlock): nil
                case .failure(let error): throw error
            }
        guard let journal = consume opened else { return }
        let cleared = Result { () throws(DomainError<AutomationReason>) in try journal.clear() }
        try AggregateError.reconcile(cleared, cleanup: journal.close()) { first, second in
            DomainError<AutomationReason>(subject: path.string, reason: .attempts([first, second]))
        }
    }

    nonisolated func holding<Value, Failure: Error>(
        excluding target: @escaping @Sendable (NSRunningApplication) -> Bool,
        _ body: () async throws(Failure) -> Value,
    ) async throws(DomainError<AutomationReason>) -> (value: Result<Value, Failure>, released: DomainError<AutomationReason>?) {
        let (front, keyFocus) = try DomainError<AutomationReason>.mapping((ProcessSerial.frontProcess(), ProcessSerial.keyFocusProcess()))
        let holders = [front, keyFocus].compactMap { pid in pid.flatMap(NSRunningApplication.init(processIdentifier:)) }
        guard !holders.contains(where: target) else {
            return (await Result { () async throws(Failure) in try await body() }, nil)
        }
        let id = try await acquire(excluding: target)
        let value = await Result { () async throws(Failure) in try await body() }
        let released: DomainError<AutomationReason>? =
            switch await release(id) {
                case .success: nil
                case .failure(let error): error
            }
        return (value, released)
    }

    private func acquire(excluding target: @escaping @Sendable (NSRunningApplication) -> Bool) async throws(DomainError<AutomationReason>) -> UUID {
        let cancelled = DomainError<AutomationReason>(subject: path.string, reason: .cancelled)
        return try await turns.perform(for: path, cancelled: cancelled) { () async throws(DomainError<AutomationReason>) in
            let id = UUID()
            var acquiring =
                switch held.take() {
                    case let existing?: existing
                    case nil: try await openHeld(cancelled: cancelled)
                }
            acquiring.holds[id] = (target, [])
            let synced = Result { () throws(DomainError<AutomationReason>) in try acquiring.sync() }
            held = consume acquiring
            do throws(DomainError<AutomationReason>) {
                try synced.get()
            } catch {
                if case .failure(let unreleased) = release(id) {
                    throw DomainError<AutomationReason>(subject: "permitted front list", reason: .attempts([error, unreleased]))
                }
                throw error
            }
            return id
        }
    }

    private func openHeld(cancelled: DomainError<AutomationReason>) async throws(DomainError<AutomationReason>) -> Held {
        let journal = try Journal(path: path)
        do throws(DomainError<AutomationReason>) {
            do throws(Errno) {
                try await journal.descriptor.lock(.exclusive)
            } catch {
                throw error == .canceled ? cancelled : DomainError<AutomationReason>(subject: path.string, reason: .system(error))
            }
            guard !Task.isCancelled else { throw cancelled }
            try journal.clear()
            let listed = try DomainError<AutomationReason>.mapping(ProcessSerial.permittedFrontCount())
            guard listed == 0 else {
                throw DomainError<AutomationReason>(subject: "permitted front list", reason: .frontListHeld(entries: listed))
            }
        } catch {
            if case .failure(let unclosed) = journal.close() {
                throw DomainError<AutomationReason>(subject: "permitted front list", reason: .attempts([error, unclosed]))
            }
            throw error
        }
        let id = UUID()
        let observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: nil) { [weak self] notification in
            guard let self,
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                let serial = ProcessSerial.fromLaunchNotification(notification.userInfo)
            else { return }
            Task { await self.recordLaunch(application: application, serial: serial, grant: id) }
        }
        return Held(id: id, journal: journal, launches: observer)
    }

    func permit(_ process: pid_t) -> Result<Void, DomainError<AutomationReason>> {
        guard var permitting = held.take() else { return .success(()) }
        permitting.holds = permitting.holds.mapValues { hold in (hold.excludes, hold.permitted.union([process])) }
        let synced = Result { () throws(DomainError<AutomationReason>) in try permitting.sync() }
        held = consume permitting
        return synced
    }

    private func recordLaunch(application: NSRunningApplication, serial: ProcessSerial, grant: UUID) {
        guard var joining = held.take() else { return }
        guard joining.id == grant, joining.permits(application), !joining.listed.contains(serial) else {
            held = consume joining
            return
        }
        let outcome = joining.journal.add([serial])
        joining.listed.formUnion(outcome.added)
        if case .failure(let failure) = outcome.result { joining.joinFailures.append(failure) }
        held = consume joining
    }

    private func release(_ hold: UUID) -> Result<Void, DomainError<AutomationReason>> {
        guard var releasing = held.take() else { return .success(()) }
        guard releasing.holds.removeValue(forKey: hold) != nil else {
            held = consume releasing
            return .success(())
        }
        guard releasing.holds.isEmpty else {
            let synced = Result { () throws(DomainError<AutomationReason>) in try releasing.sync() }
            held = consume releasing
            return synced
        }
        NSWorkspace.shared.notificationCenter.removeObserver(releasing.launches)
        let joiningFailures = releasing.joinFailures
        let cleared = Result { () throws(DomainError<AutomationReason>) in try releasing.journal.clear() }
        let closed = releasing.journal.close()
        let failures =
            joiningFailures
            + [cleared, closed].compactMap { outcome in
                switch outcome {
                    case .success: nil
                    case .failure(let error): error
                }
            }
        return Self.outcome(failures, subject: path.string)
    }

    private static func outcome(_ failures: [DomainError<AutomationReason>], subject: String) -> Result<Void, DomainError<AutomationReason>> {
        switch failures.count {
            case 0: .success(())
            case 1: .failure(failures[0])
            default: .failure(DomainError<AutomationReason>(subject: subject, reason: .attempts(failures)))
        }
    }
}
