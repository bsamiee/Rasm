internal import Darwin
internal import Dispatch
internal import Files
public import Subprocess
internal import System

// --- [MODELS] --------------------------------------------------------------------------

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
    // --- [OBSERVATION]

    static func watch(_ process: ProcessInstance) -> AsyncStream<Result<Self, Errno>> {
        let (exits, exit) = AsyncStream<Result<Self, Errno>>.makeStream(bufferingPolicy: .bufferingOldest(1))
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
                    let queue = owner.intoRaw()
                    let source = DispatchSource.makeReadSource(fileDescriptor: queue.rawValue, queue: .global())
                    source.setCancelHandler { _ = Darwin.close(queue.rawValue) }
                    source.setEventHandler {
                        switch Result(catching: { () throws(Errno) in try readEvent(from: queue) }) {
                        case .success(let observed?): finish(.success(observed), to: exit)
                        case .success(nil): break
                        case .failure(let error): finish(.failure(error), to: exit)
                        }
                    }
                    exit.onTermination = { _ in source.cancel() }
                    source.activate()
                }
            }
        } catch  where error == .noSuchProcess { finish(Result(catching: { () throws(Errno) in .unobserved(try status(of: process)) }), to: exit) } catch { finish(.failure(error), to: exit) }
        return exits
    }

    private static func finish(_ outcome: Result<Self, Errno>, to exit: AsyncStream<Result<Self, Errno>>.Continuation) {
        exit.yield(outcome)
        exit.finish()
    }

    private static func status(of process: ProcessInstance) throws(Errno) -> TerminationStatus? {
        switch try process.presence() {
        case .living, .gone, .replaced: return nil
        case .zombie:
            var info = unsafe siginfo_t()
            let waited: Int32 = unsafe waitid(P_PID, id_t(process.pid), &info, WEXITED | WNOHANG | WNOWAIT)
            let error = Errno(rawValue: errno)
            return switch (waited, unsafe info.si_pid, unsafe info.si_code) {
            case (-1, _, _) where error == .interrupted: try status(of: process)
            case (-1, _, _) where error == .noChildProcess: nil
            case (-1, _, _): throw error
            case (0, process.pid, CLD_EXITED) where try process.presence() == .zombie: .exited(unsafe info.si_status)
            case (0, process.pid, CLD_KILLED), (0, process.pid, CLD_DUMPED): try process.presence() == .zombie ? .signaled(unsafe info.si_status) : nil
            case (0, _, _): nil
            default: throw .ioError
            }
        }
    }

    private static func openWatch(of pid: pid_t) throws(Errno) -> OwnedFileDescriptor {
        let descriptor = kqueue()
        switch descriptor {
        case ..<0: throw Errno(rawValue: errno)
        default:
            let owner = OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
            try owner.descriptor.preventInheritance()
            let notes: UInt32 = NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL)
            do throws(Errno) { try register(pid, notes: notes | UInt32(NOTE_EXITSTATUS), on: descriptor) } catch  where error == .permissionDenied { try register(pid, notes: notes, on: descriptor) }
            return owner
        }
    }

    private static func register(_ pid: pid_t, notes: UInt32, on queue: Int32) throws(Errno) {
        var change = unsafe kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: notes, data: 0, udata: nil)
        switch unsafe kevent(queue, &change, 1, nil, 0, nil) {
        case 0: break
        default:
            let error = Errno(rawValue: errno)
            switch error {
            case .interrupted: try register(pid, notes: notes, on: queue)
            default: throw error
            }
        }
    }

    private static func readEvent(from queue: FileDescriptor) throws(Errno) -> Self? {
        var event = unsafe kevent()
        var now = timespec()
        return switch unsafe kevent(queue.rawValue, nil, 0, &event, 1, &now) {
        case 1:
            switch (unsafe event.flags, unsafe event.fflags, unsafe Int32(truncatingIfNeeded: event.data)) {
            case (let flags, _, let error) where flags & UInt16(EV_ERROR) != 0: throw Errno(rawValue: error)
            case (_, let notes, let data) where notes & UInt32(NOTE_EXITSTATUS) != 0:
                .exited(data & _WSTOPPED == 0 ? .exited(data >> 8 & 0xff) : .signaled(data & _WSTOPPED), detail: Detail.all(in: data))
            case (_, _, let data): .statusWithheld(detail: Detail.all(in: data))
            }
        case 0: nil
        default:
            switch Errno(rawValue: errno) {
            case .interrupted: try readEvent(from: queue)
            case let error: throw error
            }
        }
    }
}
