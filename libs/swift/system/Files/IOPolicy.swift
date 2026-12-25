internal import Darwin
internal import Synchronization
public import System

// --- [VALUES] --------------------------------------------------------------------------

private let processPolicyOwner = Mutex<UInt64?>(nil)

// --- [TYPES] ---------------------------------------------------------------------------

public enum IOPolicy: Hashable, Sendable {
    public enum Scope: Hashable, Sendable {
        case process
        case thread
    }

    public enum Priority: Hashable, Sendable {
        case `default`
        case important
        case passive
        case throttle
        case utility
        case standard

        fileprivate var value: Int32 {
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

    private var codes: (type: Int32, scope: Scope, value: Int32) {
        switch self {
        case .disk(let priority): (IOPOL_TYPE_DISK, .thread, priority.value)
        case .updatesAccessTimes(let updates): (IOPOL_TYPE_VFS_ATIME_UPDATES, .thread, updates ? IOPOL_ATIME_UPDATES_DEFAULT : IOPOL_ATIME_UPDATES_OFF)
        case .materializesDatalessFiles(let materialize?):
            (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, .thread, materialize ? IOPOL_MATERIALIZE_DATALESS_FILES_ON : IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        case .materializesDatalessFiles(nil): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, .thread, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)
        case .resolvesTriggers(let resolves): (IOPOL_TYPE_VFS_TRIGGER_RESOLVE, .process, resolves ? IOPOL_VFS_TRIGGER_RESOLVE_DEFAULT : IOPOL_VFS_TRIGGER_RESOLVE_OFF)
        case .forcesNoDataVolume(let forces): (IOPOL_TYPE_VFS_STATFS_NO_DATA_VOLUME, .process, forces ? IOPOL_VFS_STATFS_FORCE_NO_DATA_VOLUME : IOPOL_VFS_STATFS_NO_DATA_VOLUME_DEFAULT)
        case .ignoresContentProtection(let ignores): (IOPOL_TYPE_VFS_CONTENT_PROTECTION, .process, ignores ? IOPOL_VFS_CONTENT_PROTECTION_IGNORE : IOPOL_VFS_CONTENT_PROTECTION_DEFAULT)
        }
    }

    public func apply(scope: Scope? = nil) throws(Errno) {
        let (type, inherent, value) = codes
        try (scope ?? inherent).reserving { scope throws(Errno) in _ = try fileCall { setiopolicy_np(type, scope, value) } }
    }

    public func withApplied<Value, Failure: Error>(scope: Scope? = nil, _ body: () throws(Failure) -> Value) throws(Errno) -> (value: Result<Value, Failure>, restored: Errno?) {
        let (type, inherent, value) = codes
        return try (scope ?? inherent).reserving { scope throws(Errno) in
            let previous = try fileCall { getiopolicy_np(type, scope) }
            _ = try fileCall { setiopolicy_np(type, scope, value) }
            let outcome = Result(catching: body)
            do throws(Errno) {
                _ = try fileCall { setiopolicy_np(type, scope, previous) }
                return (outcome, nil)
            } catch { return (outcome, error) }
        }
    }
}

extension IOPolicy.Scope {
    fileprivate func reserving<Value>(_ operation: (Int32) throws(Errno) -> Value) throws(Errno) -> Value {
        switch self {
        case .thread: return try operation(IOPOL_SCOPE_THREAD)
        case .process:
            var thread: UInt64 = 0
            _ = unsafe pthread_threadid_np(nil, &thread)
            let previous = try processPolicyOwner.withLock { owner throws(Errno) in
                switch owner {
                case nil, thread: exchange(&owner, with: thread)
                case .some: throw .resourceBusy
                }
            }
            defer { processPolicyOwner.withLock { owner in owner = previous } }
            return try operation(IOPOL_SCOPE_PROCESS)
        }
    }
}
