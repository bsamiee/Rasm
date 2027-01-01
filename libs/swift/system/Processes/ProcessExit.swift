internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
public import Subprocess
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum ProcessExit: Equatable, Sendable {
    public enum Detail: String, CaseIterable, Encodable, Sendable {
        case memory
        case codeSigning
        case decryption

        private var note: Int32 {
            switch self {
            case .memory: NOTE_EXIT_MEMORY
            case .codeSigning: NOTE_EXIT_CSERROR
            case .decryption: NOTE_EXIT_DECRYPTFAIL
            }
        }

        static func all(in data: Int32) -> [Self] { allCases.filter { detail in data & detail.note != 0 } }
    }

    case exited(TerminationStatus, detail: [Detail])
    case statusWithheld(detail: [Detail])
    case unobserved(TerminationStatus?)

    private static let reportingSignals: Set<TerminationStatus.Code> = [SIGQUIT, SIGILL, SIGTRAP, SIGABRT, SIGEMT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS]

    public var producesReport: Bool? {
        switch self {
        case .exited(.exited, let detail): detail.contains(.codeSigning)
        case .exited(.signaled(let signal), let detail): detail.contains(.codeSigning) || Self.reportingSignals.contains(signal)
        case .statusWithheld(let detail) where detail.contains(.codeSigning): true
        case .unobserved(.some(.exited)): false
        case .unobserved(.some(.signaled(let signal))) where Self.reportingSignals.contains(signal): true
        case .statusWithheld, .unobserved: nil
        }
    }
}

extension ProcessExit {
    init(reaping pid: pid_t, seenBy watch: FileDescriptor?) {
        var status: Int32 = 0
        let reaped = try? fileCall(retryingInterrupts: true) { unsafe waitpid(pid, &status, 0) }
        let seen = watch.flatMap { queue -> Self? in
            let owner = OwnedFileDescriptor(queue)
            defer { extendLifetime(owner) }
            return try? Self.readEvent(from: owner.descriptor)?.exit
        }
        self =
            switch (seen, reaped == pid) {
            case (.statusWithheld(let detail)?, true): .exited(TerminationStatus(waitStatus: status), detail: detail)
            case (let exit?, _): exit
            case (nil, true): .exited(TerminationStatus(waitStatus: status), detail: [])
            default: .unobserved(nil)
            }
    }

    private static func openQueue() throws(Errno) -> OwnedFileDescriptor {
        let owner = OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall { kqueue() }))
        try owner.descriptor.preventInheritance()
        return owner
    }

    static func openWatch(of pid: pid_t) throws(Errno) -> OwnedFileDescriptor {
        try Errno.require(pid > 0, .noSuchProcess)
        let owner = try openQueue()
        let (queue, notes) = (owner.descriptor.rawValue, NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL))
        do throws(Errno) { try register(pid, notes: notes | UInt32(NOTE_EXITSTATUS), on: queue) } catch where error == .permissionDenied { try register(pid, notes: notes, on: queue) }
        return owner
    }

    private static func register(_ pid: pid_t, notes: UInt32, on queue: Int32) throws(Errno) {
        var change = unsafe kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: notes, data: 0, udata: nil)
        _ = try fileCall(retryingInterrupts: true) { unsafe kevent(queue, &change, 1, nil, 0, nil) }
    }

    fileprivate static func readEvent(from queue: FileDescriptor) throws(Errno) -> (pid: pid_t, exit: Self)? {
        var event = unsafe kevent()
        var now = timespec()
        let received = try fileCall(retryingInterrupts: true) { unsafe kevent(queue.rawValue, nil, 0, &event, 1, &now) }
        let pid = unsafe pid_t(truncatingIfNeeded: event.ident)
        return switch (received, unsafe event.flags & UInt16(EV_ERROR), unsafe event.fflags & UInt32(NOTE_EXITSTATUS), unsafe Int32(truncatingIfNeeded: event.data)) {
        case (0, _, _, _): nil
        case (_, 1..., _, let error): throw Errno(rawValue: error)
        case (_, _, 1..., let data): (pid, .exited(TerminationStatus(waitStatus: data), detail: Detail.all(in: data)))
        case (_, _, _, let data): (pid, .statusWithheld(detail: Detail.all(in: data)))
        }
    }

    static func awaitGroup(_ group: pid_t, sending signal: () throws(ProcessError) -> Void) async throws(ProcessError) {
        switch Result(catching: openQueue) {
        case .failure(let error):
            try signal()
            throw .system(error)
        case .success(let owner):
            defer { extendLifetime(owner) }
            let queue = owner.descriptor
            let watched = Result { () throws(Errno) in
                try ProcessInstance.living(inGroup: group).map { member in
                    let failure = Errno.failure { () throws(Errno) in
                        try register(member.pid, notes: NOTE_EXIT | UInt32(NOTE_EXITSTATUS), on: queue.rawValue)
                        try Errno.require(member.presence() != .replaced, .noSuchProcess)
                    }
                    return (member, failure)
                }
            }
            try signal()
            let registrations = try watched.mapError(ProcessError.system).get()
            let pending = Set(
                registrations.compactMap { member, failure in
                    let current = getpgid(member.pid)
                    return failure == nil && (current == group || current < 0) ? member.pid : nil
                })
            switch pending.count {
            case 0: break
            default:
                let watch = observe(pending, on: queue)
                defer { await watch.end() }
                _ = try await watch.exit.wait().mapError(ProcessError.system).get()
            }
            try registrations.compactMap { _, failure in failure }.first { $0 != .noSuchProcess }.map(ProcessError.system)?.raise()
        }
    }

    fileprivate static func observe(_ members: Set<pid_t>, on queue: FileDescriptor) -> (exit: Deferred<Self, Errno>, end: @Sendable () async -> Void) {
        let pending = Mutex(members)
        let exit = Deferred<Self, Errno>()
        let source = DispatchSource.makeReadSource(fileDescriptor: queue.rawValue, queue: .global(qos: .utility))
        source.setEventHandler {
            do throws(Errno) {
                while let event = try readEvent(from: queue) {
                    let last = pending.withLock { members in members.remove(event.pid) != nil && members.isEmpty }
                    (last ? exit : nil)?.resolve(event.exit)
                }
            } catch { exit.resolve(with: .failure(error)) }
        }
        return (exit, monitor(source))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    public func waitForExit() async throws(Errno) -> ProcessExit {
        try Errno.require(!Task.isCancelled, .canceled)
        try Errno.require(pid > 0, .noSuchProcess)
        do throws(Errno) {
            let watch = try ProcessExit.openWatch(of: pid)
            switch try presence() {
            case .replaced, .gone: return .unobserved(nil)
            case .zombie:
                return switch try ProcessExit.readEvent(from: watch.descriptor)?.exit {
                case let exit?: exit
                case nil: try await unobservedExit()
                }
            case .living:
                let observed = ProcessExit.observe([pid], on: watch.descriptor)
                defer {
                    await observed.end()
                    extendLifetime(watch)
                }
                return try await (observed.exit.outcome() ?? .failure(.canceled)).get()
            }
        } catch where error == .noSuchProcess { return try await unobservedExit() }
    }

    private func unobservedExit() async throws(Errno) -> ProcessExit {
        let exit = Deferred<ProcessExit, Errno>()
        DispatchQueue.global(qos: .utility).async { exit.resolve(with: Result(catching: self.terminationStatus).map(ProcessExit.unobserved)) }
        return try await (exit.outcome() ?? .failure(.canceled)).get()
    }

    private func terminationStatus() throws(Errno) -> TerminationStatus? {
        do throws(Errno) {
            switch try presence() {
            case .gone, .replaced, .living: return nil
            case .zombie:
                let status = try TerminationStatus.unreaped(pid)
                return try presence() == .zombie ? status : nil
            }
        } catch where error == .noChildProcess { return nil }
    }
}

extension TerminationStatus {
    init(waitStatus status: Int32) { self = status & _WSTOPPED == 0 ? .exited(status >> 8 & 0xff) : .signaled(status & _WSTOPPED) }

    static func unreaped(_ pid: pid_t, options: Int32 = 0) throws(Errno) -> Self? {
        try Errno.require(pid > 0, .noSuchProcess)
        var info = unsafe siginfo_t()
        _ = try fileCall(retryingInterrupts: true) { unsafe waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | options) }
        return switch (unsafe info.si_pid, unsafe info.si_code) {
        case (pid, CLD_EXITED): .exited(unsafe info.si_status)
        case (pid, CLD_KILLED), (pid, CLD_DUMPED): .signaled(unsafe info.si_status)
        default: nil
        }
    }

    static func pending(for child: ProcessIdentifier) throws(Errno) -> Self? { try unreaped(child.value, options: WNOHANG) }

    static func observe(_ child: ProcessIdentifier, finishing pipes: [ChunkReader], reportingExitSeparately: Bool = false) -> (exit: Deferred<Self, Errno>, end: @Sendable () async -> Void) {
        let exit = Deferred<Self, Errno>()
        let source = DispatchSource.makeProcessSource(identifier: child.value, eventMask: .exit, queue: .global(qos: .utility))
        @Sendable func finish(_ status: Result<Self, Errno>) {
            pipes.forEach { pipe in pipe.finish(throwing: reportingExitSeparately ? nil : status.failure) }
            exit.resolve(with: status)
        }
        source.setRegistrationHandler { do throws(Errno) { try pending(for: child).map { status in finish(.success(status)) } } catch { finish(.failure(error)) } }
        source.setEventHandler {
            switch exit.result {
            case nil: finish(Result { () throws(Errno) in try Errno.require(unreaped(child.value), or: .noChildProcess) })
            case .some: ()
            }
        }
        return (exit, monitor(source))
    }
}

private func monitor(_ source: some DispatchSourceProtocol & Sendable) -> @Sendable () async -> Void {
    let closed = Deferred<Void, Never>()
    source.setCancelHandler { closed.resolve() }
    source.activate()
    return {
        source.cancel()
        _ = await closed.wait()
    }
}
