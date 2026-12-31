internal import Darwin
public import System

// --- [TYPES] ---------------------------------------------------------------------------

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
    let thread: (id: UInt64, flavor: Int32)
    let time: Duration
    let at: SuspendingClock.Instant
}

extension MainThread {
    public init(of instance: ProcessInstance, threadID: UInt64? = nil) throws(Errno) {
        self = try instance.sample { () throws(Errno) in
            let (id, flavor) =
                switch threadID {
                case let explicit?: (explicit, PROC_PIDTHREADID64INFO)
                case nil: (try information(of: instance.pid, PROC_PIDLISTTHREADS, as: UInt64.self), PROC_PIDTHREADINFO)
                }
            let thread = try information(of: instance.pid, flavor, as: proc_threadinfo.self, argument: id)
            let process = try information(of: instance.pid, PROC_PIDTBSDINFO, as: proc_bsdinfo.self)
            return (Self(process, thread, at: .now, id: id, flavor: flavor), process)
        }
    }

    init(_ process: proc_bsdinfo, _ thread: proc_threadinfo, at instant: SuspendingClock.Instant, id: UInt64 = 0, flavor: Int32 = PROC_PIDTHREADINFO) {
        let traced: Bool = process.pbi_flags & UInt32(PROC_FLAG_TRACED) != 0
        let starved: Bool = process.pbi_flags & UInt32(PROC_FLAG_PA_THROTTLE | PROC_FLAG_PA_SUSP) != 0
        let state: Status =
            switch (Int32(bitPattern: process.pbi_status), thread.pth_run_state) {
            case (SSTOP, _),
                (_, TH_STATE_STOPPED) where !starved, (_, TH_STATE_HALTED) where !starved:
                traced ? .traced : .stopped
            case _ where starved: .throttled
            case (_, TH_STATE_UNINTERRUPTIBLE): .uninterruptible
            case (_, TH_STATE_RUNNING): .running
            default: .sleeping
            }
        self.init(state: state, process: ProcessInstance(process), thread: (id, flavor), time: .nanoseconds(thread.pth_user_time) + .nanoseconds(thread.pth_system_time), at: instant)
    }

    public func status(since earlier: Self, minimumRunningFraction: Double = 0.5) -> Status {
        let interval = earlier.at.duration(to: at)
        let ran = time - earlier.time
        let validSample = process == earlier.process && thread == earlier.thread && interval > .zero && ran >= .zero
        return switch state {
        case .running where validSample && ran / interval < min(max(0, minimumRunningFraction), 1): .runnable
        case .sleeping where validSample && ran > .zero: .running
        default: state
        }
    }
}
