import Darwin
@unsafe @preconcurrency import Dispatch
package import Subprocess
import System

// --- [MODELS] --------------------------------------------------------------------------

package enum ProcessExit: Equatable, Sendable {
    package enum Detail: String, CaseIterable, Encodable, Sendable {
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

    private static let reportingSignals: Set<TerminationStatus> = Set([SIGQUIT, SIGILL, SIGTRAP, SIGABRT, SIGEMT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS].map(TerminationStatus.signaled))

    package var producesReport: Bool? {
        switch self {
            case .exited(let status, let detail): detail.contains(.codeSigning) || Self.reportingSignals.contains(status)
            case .statusWithheld(let detail) where detail.contains(.codeSigning): true
            case .unobserved(.some(.exited)): false
            case .unobserved(let status?) where Self.reportingSignals.contains(status): true
            case .statusWithheld, .unobserved: nil
        }
    }
}

extension ProcessExit {
    // --- [OBSERVATION]

    static func watch(_ process: ProcessInstance) -> AsyncStream<Result<Self, Errno>> {
        let (exits, exit) = AsyncStream<Result<Self, Errno>>.makeStream()
        let notes: UInt32 = NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL)
        let watched = Result { () throws(Errno) -> (queue: FileDescriptor, status: Bool) in
            do throws(Errno) {
                return (try kqueueWatch(process.pid, notes: notes | UInt32(NOTE_EXITSTATUS), flags: EV_ONESHOT), true)
            } catch  where error == .permissionDenied {
                return (try kqueueWatch(process.pid, notes: notes, flags: EV_ONESHOT), false)
            }
        }
        switch watched {
            case .success(let (queue, status)):
                let source = DispatchSource.makeReadSource(fileDescriptor: queue.rawValue, queue: .global())
                source.setCancelHandler { _ = Darwin.close(queue.rawValue) }
                source.setRegistrationHandler {
                    guard process.hasExited else { return }
                    deliverExit(from: queue, status: status, to: exit)
                    source.cancel()
                }
                source.setEventHandler {
                    deliverExit(from: queue, status: status, to: exit)
                    source.cancel()
                }
                exit.onTermination = { _ in source.cancel() }
                source.activate()
            case .failure(let error) where error == .noSuchProcess:
                var info = unsafe siginfo_t()
                let waited: Int32 = unsafe waitid(P_PID, id_t(process.pid), &info, WEXITED | WNOHANG | WNOWAIT)
                let ended: TerminationStatus = unsafe info.si_code == CLD_EXITED ? .exited(info.si_status) : .signaled(info.si_status)
                exit.yield(.success(.unobserved(unsafe waited == 0 && info.si_pid == process.pid ? ended : nil)))
                exit.finish()
            case .failure(let error):
                exit.yield(.failure(error))
                exit.finish()
        }
        return exits
    }

    private static func deliverExit(from queue: FileDescriptor, status: Bool, to exit: AsyncStream<Result<Self, Errno>>.Continuation) {
        exit.yield(
            Result { () throws(Errno) -> Self in
                guard let data = try readEvent(from: queue) else { return .unobserved(nil) }
                let detail: [Detail] = Detail.all(in: data)
                let ended: TerminationStatus = data & _WSTOPPED == 0 ? .exited(data >> 8 & 0xff) : .signaled(data & _WSTOPPED)
                return status ? .exited(ended, detail: detail) : .statusWithheld(detail: detail)
            }
        )
        exit.finish()
    }

    private static func kqueueWatch(_ pid: pid_t, notes: UInt32, flags: Int32) throws(Errno) -> FileDescriptor {
        let raw = kqueue()
        guard raw >= 0 else { throw Errno(rawValue: errno) }
        guard fcntl(raw, F_SETFD, FD_CLOEXEC) == 0 else {
            let error = Errno(rawValue: errno)
            _ = Darwin.close(raw)
            throw error
        }
        var change = unsafe kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | flags), fflags: notes, data: 0, udata: nil)
        guard unsafe kevent(raw, &change, 1, nil, 0, nil) == 0 else {
            let error = Errno(rawValue: errno)
            _ = Darwin.close(raw)
            throw error
        }
        return FileDescriptor(rawValue: raw)
    }

    private static func readEvent(from queue: FileDescriptor) throws(Errno) -> Int32? {
        var event = unsafe kevent()
        var now = timespec()
        return switch unsafe kevent(queue.rawValue, nil, 0, &event, 1, &now) {
            case 1: unsafe Int32(truncatingIfNeeded: event.data)
            case 0: nil
            default: throw Errno(rawValue: errno)
        }
    }
}
