@unsafe @preconcurrency import Dispatch
import Foundation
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
        let watched = Result { () throws(Errno) -> (queue: FileHandle, status: Bool) in
            do throws(Errno) { return (try kqueueWatch(process.pid, notes: notes | UInt32(NOTE_EXITSTATUS), flags: EV_ONESHOT), true) } catch  where error == .permissionDenied {
                return (try kqueueWatch(process.pid, notes: notes, flags: EV_ONESHOT), false)
            }
        }
        switch watched {
            case .success(let (queue, status)):
                if process.hasExited {
                    deliverExit(from: queue, status: status, to: exit)
                } else {
                    exit.onTermination = { _ in queue.readabilityHandler = nil }
                    queue.readabilityHandler = { queue in deliverExit(from: queue, status: status, to: exit) }
                }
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

    static func events(_ mask: DispatchSource.ProcessEvent, of process: ProcessInstance) -> AsyncStream<Result<DispatchSource.ProcessEvent, Errno>> {
        let (events, event) = AsyncStream<Result<DispatchSource.ProcessEvent, Errno>>.makeStream()
        guard !process.hasExited else {
            if mask.contains(.exit) { event.yield(.success(.exit)) }
            event.finish()
            return events
        }
        let source = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: mask.union(.exit))
        source.setEventHandler {
            let happened = DispatchSource.ProcessEvent(rawValue: source.data)
            let reported = happened.intersection(mask)
            if !reported.isEmpty { event.yield(.success(reported)) }
            if happened.contains(.exit) {
                source.cancel()
                event.finish()
            }
        }
        source.setRegistrationHandler {
            guard process.hasExited else { return }
            if mask.contains(.exit) { event.yield(.success(.exit)) }
            source.cancel()
            event.finish()
        }
        event.onTermination = { _ in source.cancel() }
        source.activate()
        return events
    }

    private static func deliverExit(from queue: FileHandle, status: Bool, to exit: AsyncStream<Result<Self, Errno>>.Continuation) {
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

    private static func kqueueWatch(_ pid: pid_t, notes: UInt32, flags: Int32) throws(Errno) -> FileHandle {
        let descriptor = kqueue()
        guard descriptor >= 0 else { throw Errno(rawValue: errno) }
        let queue = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw Errno(rawValue: errno) }
        var change = unsafe kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | flags), fflags: notes, data: 0, udata: nil)
        guard unsafe kevent(descriptor, &change, 1, nil, 0, nil) == 0 else { throw Errno(rawValue: errno) }
        return queue
    }

    private static func readEvent(from queue: FileHandle) throws(Errno) -> Int32? {
        var event = unsafe kevent()
        var now = timespec()
        return switch unsafe kevent(queue.fileDescriptor, nil, 0, &event, 1, &now) {
            case 1: unsafe Int32(truncatingIfNeeded: event.data)
            case 0: nil
            default: throw Errno(rawValue: errno)
        }
    }
}
