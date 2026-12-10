internal import Darwin
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct MainThread: Sendable {
    package enum Status: String, Encodable, Sendable {
        case running
        case runnable
        case throttled
        case uninterruptible
        case sleeping
        case stopped
        case traced
    }

    package let state: Status
    let time: Duration
    let at: SuspendingClock.Instant
}

extension MainThread {
    package init(of instance: ProcessInstance) throws(Errno) {
        let (process, thread): (proc_bsdinfo, proc_threadinfo) = try instance.read(exited: .noSuchProcess) { () throws(Errno) -> (proc_bsdinfo, proc_threadinfo) in
            let process = try information(of: instance.pid, PROC_PIDTBSDINFO, as: proc_bsdinfo.self)
            let thread = try information(of: instance.pid, PROC_PIDTHREADINFO, as: proc_threadinfo.self, argument: information(of: instance.pid, PROC_PIDLISTTHREADS, as: UInt64.self))
            return (process, thread)
        }
        self.init(process, thread, at: .now)
    }

    init(_ process: proc_bsdinfo, _ thread: proc_threadinfo, at instant: SuspendingClock.Instant) {
        let traced: Bool = process.pbi_flags & UInt32(PROC_FLAG_TRACED) != 0
        let starved: Bool = process.pbi_flags & UInt32(PROC_FLAG_PA_THROTTLE | PROC_FLAG_PA_SUSP) != 0
        let state: Status =
            switch (Int32(process.pbi_status), traced, starved, thread.pth_run_state) {
                case (SSTOP, true, _, _), (_, true, false, TH_STATE_STOPPED): .traced
                case (SSTOP, false, _, _), (_, false, false, TH_STATE_STOPPED): .stopped
                case (_, _, true, _): .throttled
                case (_, _, false, TH_STATE_UNINTERRUPTIBLE): .uninterruptible
                case (_, _, false, TH_STATE_RUNNING): .running
                case (_, _, false, _): .sleeping
            }
        self.init(state: state, time: .nanoseconds(thread.pth_user_time + thread.pth_system_time), at: instant)
    }

    package func status(since earlier: Self) -> Status {
        switch (state, time - earlier.time) {
            case (.running, let ran) where ran * 2 < earlier.at.duration(to: at): .runnable
            case (.sleeping, let ran) where ran > .zero: .running
            case (let state, _): state
        }
    }
}
