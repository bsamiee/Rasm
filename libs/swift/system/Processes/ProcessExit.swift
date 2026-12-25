internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Files
public import Subprocess
internal import System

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
    static func watch(_ process: ProcessInstance) -> ResultStream<Self, Errno> {
        let (exits, exit) = ResultStream<Self, Errno>.makeStream(bufferingPolicy: .bufferingOldest(1))
        do throws(Errno) {
            switch try process.presence() {
            case .replaced, .gone: finish(.success(.unobserved(nil)), to: exit)
            case .zombie: finish(.success(.unobserved(try status(of: process))), to: exit)
            case .living:
                let owner = try openWatch(of: process.pid)
                switch try process.presence() {
                case .replaced, .gone: finish(.success(.unobserved(nil)), to: exit)
                case .zombie:
                    let observed: Self =
                        switch try readEvent(from: owner.descriptor) {
                        case let observed?: observed
                        case nil: .unobserved(try status(of: process))
                        }
                    finish(.success(observed), to: exit)
                case .living:
                    let queue = owner.relinquish()
                    let source = DispatchSource.makeReadSource(fileDescriptor: queue.rawValue, queue: .global())
                    source.setCancelHandler { _ = Darwin.close(queue.rawValue) }
                    source.setEventHandler {
                        switch Result(catching: { () throws(Errno) in try readEvent(from: queue) }) {
                        case .success(let observed?): finish(.success(observed), to: exit)
                        case .success(nil): ()
                        case .failure(let error): finish(.failure(error), to: exit)
                        }
                    }
                    exit.onTermination = { _ in source.cancel() }
                    source.activate()
                }
            }
        } catch where error == .noSuchProcess { finish(Result(catching: { () throws(Errno) in .unobserved(try status(of: process)) }), to: exit) } catch { finish(.failure(error), to: exit) }
        return exits
    }

    private static func finish(_ outcome: Result<Self, Errno>, to exit: ResultStream<Self, Errno>.Continuation) {
        switch outcome {
        case .success(let observed):
            exit.yield(observed)
            exit.finish()
        case .failure(let error): exit.finish(throwing: error)
        }
    }

    private static func status(of process: ProcessInstance) throws(Errno) -> TerminationStatus? {
        switch try process.presence() {
        case .living, .gone, .replaced: return nil
        case .zombie:
            var info = unsafe siginfo_t()
            do throws(Errno) {
                _ = try fileCall(retryingInterrupts: true) { unsafe waitid(P_PID, id_t(process.pid), &info, WEXITED | WNOHANG | WNOWAIT) }
                let outcome: TerminationStatus? =
                    switch (unsafe info.si_pid, unsafe info.si_code) {
                    case (process.pid, CLD_EXITED): .exited(unsafe info.si_status)
                    case (process.pid, CLD_KILLED), (process.pid, CLD_DUMPED): .signaled(unsafe info.si_status)
                    default: nil
                    }
                return try outcome.flatMap { status throws(Errno) in try process.presence() == .zombie ? status : nil }
            } catch where error == .noChildProcess { return nil }
        }
    }

    private static func openWatch(of pid: pid_t) throws(Errno) -> OwnedFileDescriptor {
        let descriptor = try fileCall { kqueue() }
        let owner = OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
        try owner.descriptor.preventInheritance()
        let notes: UInt32 = NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL)
        do throws(Errno) { try register(pid, notes: notes | UInt32(NOTE_EXITSTATUS), on: descriptor) } catch where error == .permissionDenied { try register(pid, notes: notes, on: descriptor) }
        return owner
    }

    private static func register(_ pid: pid_t, notes: UInt32, on queue: Int32) throws(Errno) {
        var change = unsafe kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: notes, data: 0, udata: nil)
        _ = try fileCall(retryingInterrupts: true) { unsafe kevent(queue, &change, 1, nil, 0, nil) }
    }

    private static func readEvent(from queue: FileDescriptor) throws(Errno) -> Self? {
        var event = unsafe kevent()
        var now = timespec()
        return switch try fileCall(retryingInterrupts: true, { unsafe kevent(queue.rawValue, nil, 0, &event, 1, &now) }) {
        case 1:
            switch (unsafe event.flags, unsafe event.fflags, unsafe Int32(truncatingIfNeeded: event.data)) {
            case (let flags, _, let error) where flags & UInt16(EV_ERROR) != 0: throw Errno(rawValue: error)
            case (_, let notes, let data) where notes & UInt32(NOTE_EXITSTATUS) != 0:
                .exited(data & _WSTOPPED == 0 ? .exited(data >> 8 & 0xff) : .signaled(data & _WSTOPPED), detail: Detail.all(in: data))
            case (_, _, let data): .statusWithheld(detail: Detail.all(in: data))
            }
        default: nil
        }
    }
}
