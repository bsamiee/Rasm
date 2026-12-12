internal import Darwin
public import System

// --- [MODELS] --------------------------------------------------------------------------

public struct MainThread: Sendable {
    public enum Status: String, Encodable, Sendable {
        case running
        case runnable
        case throttled
        case uninterruptible
        case sleeping
        case stopped
        case traced
    }

    public let state: Status
    let process: ProcessInstance
    let thread: UInt64
    let time: Duration
    let at: SuspendingClock.Instant
}

extension MainThread {
    public init(of instance: ProcessInstance) throws(Errno) {
        let (process, id, thread) = try instance.read(exited: Errno.noSuchProcess) { () throws(Errno) -> (proc_bsdinfo, UInt64, proc_threadinfo) in
            let process = try information(of: instance.pid, PROC_PIDTBSDINFO, as: proc_bsdinfo.self)
            let id = try information(of: instance.pid, PROC_PIDLISTTHREADS, as: UInt64.self)
            let thread = try information(of: instance.pid, PROC_PIDTHREADINFO, as: proc_threadinfo.self, argument: id)
            return (process, id, thread)
        }
        self.init(process, thread, id: id, at: .now)
    }

    init(_ process: proc_bsdinfo, _ thread: proc_threadinfo, id: UInt64 = 0, at instant: SuspendingClock.Instant) {
        let traced: Bool = process.pbi_flags & UInt32(PROC_FLAG_TRACED) != 0
        let starved: Bool = process.pbi_flags & UInt32(PROC_FLAG_PA_THROTTLE | PROC_FLAG_PA_SUSP) != 0
        let state: Status =
            switch (Int32(process.pbi_status), traced, starved, thread.pth_run_state) {
            case (SSTOP, true, _, _), (_, true, false, TH_STATE_STOPPED), (_, true, false, TH_STATE_HALTED): .traced
            case (SSTOP, false, _, _), (_, false, false, TH_STATE_STOPPED), (_, false, false, TH_STATE_HALTED): .stopped
            case (_, _, true, _): .throttled
            case (_, _, false, TH_STATE_UNINTERRUPTIBLE): .uninterruptible
            case (_, _, false, TH_STATE_RUNNING): .running
            case (_, _, false, _): .sleeping
            }
        self.init(state: state, process: ProcessInstance(process), thread: id, time: .nanoseconds(thread.pth_user_time) + .nanoseconds(thread.pth_system_time), at: instant)
    }

    public func status(since earlier: Self, minimumRunningFraction: Double = 0.5) -> Status {
        let interval = earlier.at.duration(to: at)
        let ran = time - earlier.time
        return switch (state, process == earlier.process && thread == earlier.thread && interval > .zero && ran >= .zero) {
        case (.running, true) where ran / interval < min(max(0, minimumRunningFraction), 1): .runnable
        case (.sleeping, true) where ran > .zero: .running
        case (let state, _): state
        }
    }
}
