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
    fileprivate init(reaping pid: pid_t, seenBy watch: FileDescriptor?) {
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

    private static func openQueue() throws(Errno) -> OwnedFileDescriptor { OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall { kqueue() })) }

    fileprivate static func openWatch(of pid: pid_t) throws(Errno) -> OwnedFileDescriptor {
        try Errno.require(pid > 0, .noSuchProcess)
        let owner = try openQueue()
        let (queue, notes) = (owner.descriptor.rawValue, NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL))
        do throws(Errno) { try register(pid, notes: notes | UInt32(NOTE_EXITSTATUS), on: queue) } catch .permissionDenied, .notPermitted { try register(pid, notes: notes, on: queue) }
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
        func leader() throws(ProcessError) -> ProcessInstance? {
            do throws(Errno) {
                _ = try TerminationStatus.unreaped(group, options: WNOHANG)
                return try ProcessInstance.record(of: group, includingEnded: true).instance
            } catch .noChildProcess, .noSuchProcess { return nil } catch { throw .system(error) }
        }
        let child = try leader()
        func prepare<Value: ~Copyable>(_ operation: @autoclosure () throws(Errno) -> Value) throws(ProcessError) -> Value? {
            do throws(Errno) { return try operation() } catch {
                switch try leader() {
                case let current? where current == child:
                    try signal()
                    throw .system(error)
                default: return nil
                }
            }
        }
        while let child, let members = try prepare(ProcessInstance.living(inGroup: group)), !members.isEmpty, let owner = try prepare(openQueue()) {
            defer { extendLifetime(owner) }
            let queue = owner.descriptor
            let registrations = members.map { member in
                let failure = Errno.failure { () throws(Errno) in
                    try register(member.pid, notes: NOTE_EXIT, on: queue.rawValue)
                    try Errno.require(member.presence() != .replaced, .noSuchProcess)
                }
                return (pid: member.pid, failure: failure)
            }
            switch try leader() {
            case child?: try signal()
            default: return
            }
            let pending = Set(
                registrations.compactMap { pid, failure in
                    let current = getpgid(pid)
                    return failure == nil && (current == group || current < 0) ? pid : nil
                })
            let watch = pending.isEmpty ? nil : observe(pending, on: queue)
            defer { await watch?.end() }
            _ = try await watch?.exit.wait().mapError(ProcessError.system).get()
            try registrations.lazy.compactMap(\.failure).first { $0 != .noSuchProcess }.map(ProcessError.system)?.raise()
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
    static func ownChild(_ pid: pid_t) throws(Errno) -> (process: Self, exit: Deferred<ProcessExit, Never>) {
        @Sendable func pending() -> Result<TerminationStatus?, Errno> { Result { () throws(Errno) in try TerminationStatus.unreaped(pid, options: WNOHANG) } }
        let watch = try? ProcessExit.openWatch(of: pid).relinquish()
        let exit = Deferred<ProcessExit, Never>()
        let reaper: any DispatchSourceProtocol & Sendable =
            switch watch {
            case let queue?: DispatchSource.makeReadSource(fileDescriptor: queue.rawValue, queue: .global(qos: .utility))
            case nil: DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
            }
        reaper.setRegistrationHandler {
            switch pending() {
            case .success(.some), .failure(.noChildProcess): reaper.cancel()
            case .success(nil), .failure: break
            }
        }
        reaper.setEventHandler { reaper.cancel() }
        reaper.setCancelHandler { exit.resolve(ProcessExit(reaping: pid, seenBy: watch)) }
        defer { reaper.activate() }
        do throws(Errno) { return (try record(of: pid, includingEnded: true).instance, exit) } catch {
            switch pending() {
            case .success(nil): kill(pid, SIGKILL)
            case .success(.some), .failure: break
            }
            throw error
        }
    }

    public func waitForExit() async throws(Errno) -> ProcessExit {
        try Errno.require(!Task.isCancelled, .canceled)
        try Errno.require(pid > 0, .noSuchProcess)
        do throws(Errno) {
            let watch = try ProcessExit.openWatch(of: pid)
            defer { extendLifetime(watch) }
            switch try presence() {
            case .replaced, .gone: return .unobserved(nil)
            case .zombie:
                return switch try ProcessExit.readEvent(from: watch.descriptor)?.exit {
                case let exit?: exit
                case nil: try await unobservedExit()
                }
            case .living:
                let observed = ProcessExit.observe([pid], on: watch.descriptor)
                defer { await observed.end() }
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
    init(waitStatus status: Int32) {
        let signal = status & _WSTOPPED
        self = signal == 0 ? .exited(Code(UInt8(truncatingIfNeeded: status >> UInt8.bitWidth))) : .signaled(signal)
    }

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
        @Sendable func report(_ options: Int32) {
            do throws(Errno) {
                switch try unreaped(child.value, options: options) {
                case let status?: finish(.success(status))
                case nil where options & WNOHANG != 0: break
                case nil: finish(.failure(.noChildProcess))
                }
            } catch { finish(.failure(error)) }
        }
        source.setRegistrationHandler { report(WNOHANG) }
        source.setEventHandler { (exit.isResolved ? nil : report)?(0) }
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
