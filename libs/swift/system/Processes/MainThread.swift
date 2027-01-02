internal import Darwin
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct MainThread: Sendable {
    public enum Identity: Hashable, Sendable {
        case handle(UInt64)
        case id(UInt64)

        fileprivate func read(in pid: pid_t) throws(Errno) -> proc_threadinfo {
            switch self {
            case .handle(let handle): try information(of: pid, PROC_PIDTHREADINFO, argument: handle)
            case .id(let id): try information(of: pid, PROC_PIDTHREADID64INFO, argument: id)
            }
        }
    }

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
    public let process: ProcessInstance
    public let thread: Identity
    public let at: SuspendingClock.Instant
    private let info: proc_threadinfo

    public var name: String? { kernelName(info.pth_name) }
    public var userTime: Duration { .nanoseconds(info.pth_user_time) }
    public var systemTime: Duration { .nanoseconds(info.pth_system_time) }
    public var time: Duration { userTime + systemTime }
    public var cpuUsage: Double { Double(info.pth_cpu_usage) / Double(TH_USAGE_SCALE) }
    public var sleepTime: Duration { .seconds(info.pth_sleep_time) }
    public var priority: (current: Int32, base: Int32, maximum: Int32) { (info.pth_curpri, info.pth_priority, info.pth_maxpriority) }
    public var isIdle: Bool { info.pth_flags & TH_FLAGS_IDLE != 0 }
    public var isSwapped: Bool { info.pth_flags & TH_FLAGS_SWAPPED != 0 }
}

extension MainThread {
    public init(of instance: ProcessInstance, threadID: UInt64? = nil) throws(Errno) {
        self = try instance.sample { () throws(Errno) in
            let identity: Identity =
                switch threadID {
                case let explicit?: .id(explicit)
                case nil: .handle(try information(of: instance.pid, PROC_PIDLISTTHREADS, as: UInt64.self))
                }
            let thread: proc_threadinfo = try identity.read(in: instance.pid)
            let process = try information(of: instance.pid, PROC_PIDTBSDINFO, as: proc_bsdinfo.self)
            return (Self(process, thread, at: .now, identity: identity), process)
        }
    }

    init(_ process: proc_bsdinfo, _ thread: proc_threadinfo, at instant: SuspendingClock.Instant, identity: Identity = .handle(0)) {
        let stopped: Status = process.pbi_flags & UInt32(PROC_FLAG_TRACED) != 0 ? .traced : .stopped
        let state: Status =
            switch thread.pth_run_state {
            case _ where process.pbi_status == UInt32(SSTOP): stopped
            case _ where process.pbi_flags & UInt32(PROC_FLAG_PA_THROTTLE | PROC_FLAG_PA_SUSP) != 0: .throttled
            case TH_STATE_STOPPED, TH_STATE_HALTED: stopped
            case TH_STATE_UNINTERRUPTIBLE: .uninterruptible
            case TH_STATE_RUNNING: .running
            default: .sleeping
            }
        self.init(state: state, process: ProcessInstance(process), thread: identity, at: instant, info: thread)
    }

    public func status(since earlier: Self, minimumRunningFraction: Double = 0.5) -> Status {
        let interval = earlier.at.duration(to: at)
        let ran = time - earlier.time
        let validSample = process == earlier.process && thread == earlier.thread && interval > .zero && userTime >= earlier.userTime && systemTime >= earlier.systemTime
        return switch state {
        case .running where validSample && ran / interval < min(max(0, minimumRunningFraction), 1): .runnable
        case .sleeping where validSample && ran > .zero: .running
        case .running, .runnable, .throttled, .uninterruptible, .sleeping, .stopped, .traced: state
        }
    }
}
