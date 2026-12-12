internal import Darwin
internal import Synchronization
public import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let processPolicyOwner = Mutex<UInt64?>(nil)

// --- [MODELS] --------------------------------------------------------------------------

public enum IOPolicy: Hashable, Sendable {
    public enum Scope: Hashable, Sendable {
        case process
        case thread

        var value: Int32 {
            switch self {
            case .process: IOPOL_SCOPE_PROCESS
            case .thread: IOPOL_SCOPE_THREAD
            }
        }
    }

    public enum Priority: Hashable, Sendable {
        case `default`
        case important
        case passive
        case throttle
        case utility
        case standard

        var value: Int32 {
            switch self {
            case .default: IOPOL_DEFAULT
            case .important: IOPOL_IMPORTANT
            case .passive: IOPOL_PASSIVE
            case .throttle: IOPOL_THROTTLE
            case .utility: IOPOL_UTILITY
            case .standard: IOPOL_STANDARD
            }
        }
    }

    case disk(Priority)
    case updatesAccessTimes(Bool)
    case materializesDatalessFiles(Bool?)
    case resolvesTriggers(Bool)
    case forcesNoDataVolume(Bool)
    case ignoresContentProtection(Bool)

    var codes: (type: Int32, scope: Scope, value: Int32) {
        switch self {
        case .disk(let priority): (IOPOL_TYPE_DISK, .thread, priority.value)
        case .updatesAccessTimes(let updates): (IOPOL_TYPE_VFS_ATIME_UPDATES, .thread, updates ? IOPOL_ATIME_UPDATES_DEFAULT : IOPOL_ATIME_UPDATES_OFF)
        case .materializesDatalessFiles(true?): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, .thread, IOPOL_MATERIALIZE_DATALESS_FILES_ON)
        case .materializesDatalessFiles(false?): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, .thread, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        case .materializesDatalessFiles(nil): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, .thread, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)
        case .resolvesTriggers(let resolves): (IOPOL_TYPE_VFS_TRIGGER_RESOLVE, .process, resolves ? IOPOL_VFS_TRIGGER_RESOLVE_DEFAULT : IOPOL_VFS_TRIGGER_RESOLVE_OFF)
        case .forcesNoDataVolume(let forces): (IOPOL_TYPE_VFS_STATFS_NO_DATA_VOLUME, .process, forces ? IOPOL_VFS_STATFS_FORCE_NO_DATA_VOLUME : IOPOL_VFS_STATFS_NO_DATA_VOLUME_DEFAULT)
        case .ignoresContentProtection(let ignores): (IOPOL_TYPE_VFS_CONTENT_PROTECTION, .process, ignores ? IOPOL_VFS_CONTENT_PROTECTION_IGNORE : IOPOL_VFS_CONTENT_PROTECTION_DEFAULT)
        }
    }

    public func apply(scope: Scope = .process) throws(Errno) {
        let (type, _, value) = codes
        try scope.withReservation { () throws(Errno) in _ = try fileCall { setiopolicy_np(type, scope.value, value) } }
    }

    public func withApplied<Value, Failure: Error>(scope requested: Scope? = nil, _ body: () throws(Failure) -> Value) throws(Errno) -> (value: Result<Value, Failure>, restored: Errno?) {
        let (type, inherentScope, value) = codes
        let scope = requested ?? inherentScope
        return try scope.withReservation { () throws(Errno) in
            let previous = try fileCall { getiopolicy_np(type, scope.value) }
            _ = try fileCall { setiopolicy_np(type, scope.value, value) }
            let outcome = Result(catching: body)
            return (outcome, setiopolicy_np(type, scope.value, previous) == 0 ? nil : Errno(rawValue: errno))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IOPolicy.Scope {
    fileprivate func withReservation<Value>(_ operation: () throws(Errno) -> Value) throws(Errno) -> Value {
        switch self {
        case .thread: return try operation()
        case .process:
            var thread: UInt64 = 0
            switch unsafe pthread_threadid_np(nil, &thread) {
            case 0: break
            case let status: throw Errno(rawValue: status)
            }
            let reservation: (() -> Void)? = try processPolicyOwner.withLock { owner throws(Errno) in
                switch owner {
                case nil:
                    owner = thread
                    return { processPolicyOwner.withLock { owner in owner = nil } }
                case thread: return nil
                default: throw .resourceBusy
                }
            }
            defer { reservation?() }
            return try operation()
        }
    }
}
