internal import Darwin
internal import Dispatch
package import Subprocess
internal import System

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

    private static let reportingSignals: Set<TerminationStatus.Code> = [SIGQUIT, SIGILL, SIGTRAP, SIGABRT, SIGEMT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS]

    package var producesReport: Bool? {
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

    private enum StatusAccess: Sendable {
        case available
        case withheld
    }

    static func watch(_ process: ProcessInstance) -> AsyncStream<Result<Self, Errno>> {
        let (exits, exit) = AsyncStream<Result<Self, Errno>>.makeStream()
        let notes: UInt32 = NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL)
        do throws(Errno) {
            let (queue, access): (FileDescriptor, StatusAccess)
            do throws(Errno) {
                (queue, access) = (try kqueueWatch(process.pid, notes: notes | UInt32(NOTE_EXITSTATUS), flags: EV_ONESHOT), .available)
            } catch  where error == .permissionDenied {
                (queue, access) = (try kqueueWatch(process.pid, notes: notes, flags: EV_ONESHOT), .withheld)
            }
            let source = DispatchSource.makeReadSource(fileDescriptor: queue.rawValue, queue: .global())
            source.setCancelHandler { _ = Darwin.close(queue.rawValue) }
            source.setRegistrationHandler {
                guard process.hasExited else { return }
                deliverExit(from: queue, access: access, to: exit)
            }
            source.setEventHandler { deliverExit(from: queue, access: access, to: exit) }
            exit.onTermination = { _ in source.cancel() }
            source.activate()
        } catch  where error == .noSuchProcess {
            var info = unsafe siginfo_t()
            let waited: Int32 = unsafe waitid(P_PID, id_t(process.pid), &info, WEXITED | WNOHANG | WNOWAIT)
            let ended: TerminationStatus? =
                switch (waited, unsafe info.si_pid, unsafe info.si_code) {
                    case (0, process.pid, CLD_EXITED): .exited(unsafe info.si_status)
                    case (0, process.pid, CLD_KILLED), (0, process.pid, CLD_DUMPED): .signaled(unsafe info.si_status)
                    default: nil
                }
            exit.yield(.success(.unobserved(ended)))
            exit.finish()
        } catch {
            exit.yield(.failure(error))
            exit.finish()
        }
        return exits
    }

    private static func deliverExit(from queue: FileDescriptor, access: StatusAccess, to exit: AsyncStream<Result<Self, Errno>>.Continuation) {
        exit.yield(
            Result { () throws(Errno) -> Self in
                guard let data = try readEvent(from: queue) else { return .unobserved(nil) }
                let detail: [Detail] = Detail.all(in: data)
                return switch access {
                    case .available: .exited(data & _WSTOPPED == 0 ? .exited(data >> 8 & 0xff) : .signaled(data & _WSTOPPED), detail: detail)
                    case .withheld: .statusWithheld(detail: detail)
                }
            }
        )
        exit.finish()
    }

    private static func kqueueWatch(_ pid: pid_t, notes: UInt32, flags: Int32) throws(Errno) -> FileDescriptor {
        let descriptor = kqueue()
        guard descriptor >= 0 else { throw Errno(rawValue: errno) }
        let owner = OwnedDescriptor(descriptor)
        try owner.setCloseOnExec()
        var change = unsafe kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | flags), fflags: notes, data: 0, udata: nil)
        guard unsafe kevent(descriptor, &change, 1, nil, 0, nil) == 0 else { throw Errno(rawValue: errno) }
        return owner.take()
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
