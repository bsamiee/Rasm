@unsafe @preconcurrency package import Dispatch
import Foundation
package import Subprocess
package import System

// --- [MODELS] --------------------------------------------------------------------------

package enum ExitDetail: String, CaseIterable, Encodable, Sendable {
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

    static func all(in data: Int32) -> [Self] { allCases.filter { (detail: Self) -> Bool in data & detail.note != 0 } }
}

package enum ProcessExit: Equatable, Sendable {
    case exited(TerminationStatus, detail: [ExitDetail])
    case statusWithheld(detail: [ExitDetail])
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

extension ProcessInstance {
    package func exits() -> AsyncStream<Result<ProcessExit, Errno>> {
        let (exits, exit) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let notes: UInt32 = NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL)
        let watched = Result { () throws(Errno) -> (queue: FileHandle, status: Bool) in
            do throws(Errno) { return (try watch(notes | UInt32(NOTE_EXITSTATUS), flags: EV_ONESHOT), true) } catch  where error == .permissionDenied {
                return (try watch(notes, flags: EV_ONESHOT), false)
            }
        }
        switch watched {
            case .success(let (queue, status)):
                let deliver: @Sendable (FileHandle) -> Void = { (queue: FileHandle) -> Void in
                    exit.yield(
                        Result { () throws(Errno) -> ProcessExit in
                            guard let event = try Self.event(from: queue) else { return .unobserved(nil) }
                            let detail: [ExitDetail] = ExitDetail.all(in: event.data)
                            let ended: TerminationStatus = event.data & _WSTOPPED == 0 ? .exited(event.data >> 8 & 0xff) : .signaled(event.data & _WSTOPPED)
                            return status ? .exited(ended, detail: detail) : .statusWithheld(detail: detail)
                        }
                    )
                    exit.finish()
                }
                if hasExited {
                    deliver(queue)
                } else {
                    exit.onTermination = { _ in queue.readabilityHandler = nil }
                    queue.readabilityHandler = deliver
                }
            case .failure(let error) where error == .noSuchProcess:
                exit.yield(.success(.unobserved(peekStatus())))
                exit.finish()
            case .failure(let error):
                exit.yield(.failure(error))
                exit.finish()
        }
        return exits
    }

    package func events(_ mask: DispatchSource.ProcessEvent) -> AsyncStream<Result<DispatchSource.ProcessEvent, Errno>> {
        let (events, event) = AsyncStream<Result<DispatchSource.ProcessEvent, Errno>>.makeStream()
        switch Result(catching: { () throws(Errno) -> FileHandle in try watch(UInt32(truncatingIfNeeded: mask.union(.exit).rawValue), flags: EV_CLEAR) }) {
            case .success(let queue):
                let watched: UInt = mask.rawValue
                let deliver: @Sendable (FileHandle) -> Void = { (queue: FileHandle) -> Void in
                    let happened: Result<DispatchSource.ProcessEvent, Errno> = Result { () throws(Errno) in try Self.event(from: queue)?.notes ?? [] }
                    let reported: Result<DispatchSource.ProcessEvent, Errno> = happened.map { (notes: DispatchSource.ProcessEvent) in notes.intersection(.init(rawValue: watched)) }
                    if reported != .success([]) { event.yield(reported) }
                    if happened.map({ (notes: DispatchSource.ProcessEvent) in notes.contains(.exit) }) != .success(false) { event.finish() }
                }
                if hasExited {
                    deliver(queue)
                    event.finish()
                } else {
                    event.onTermination = { _ in queue.readabilityHandler = nil }
                    queue.readabilityHandler = deliver
                }
            case .failure(let error):
                event.yield(.failure(error))
                event.finish()
        }
        return events
    }

    private func watch(_ notes: UInt32, flags: Int32) throws(Errno) -> FileHandle {
        let descriptor = kqueue()
        guard descriptor >= 0 else { throw Errno(rawValue: errno) }
        let queue = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var change = unsafe kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | flags), fflags: notes, data: 0, udata: nil)
        guard unsafe kevent(descriptor, &change, 1, nil, 0, nil) == 0 else { throw Errno(rawValue: errno) }
        return queue
    }

    private static func event(from queue: FileHandle) throws(Errno) -> (notes: DispatchSource.ProcessEvent, data: Int32)? {
        var event = unsafe kevent()
        var now = timespec()
        return switch unsafe kevent(queue.fileDescriptor, nil, 0, &event, 1, &now) {
            case 1: unsafe (DispatchSource.ProcessEvent(rawValue: UInt(event.fflags)), Int32(truncatingIfNeeded: event.data))
            case 0: nil
            default: throw Errno(rawValue: errno)
        }
    }

    private func peekStatus() -> TerminationStatus? {
        var info = unsafe siginfo_t()
        guard unsafe waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0, unsafe info.si_pid == pid else { return nil }
        return unsafe info.si_code == CLD_EXITED ? .exited(info.si_status) : .signaled(info.si_status)
    }
}
