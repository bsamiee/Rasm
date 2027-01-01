internal import Darwin
public import Encoding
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

    public func apply(to scope: Scope) throws(Errno) {
        let (type, _, value) = codes
        try scope.reserving { scope throws(Errno) in _ = try fileCall { setiopolicy_np(type, scope, value) } }
    }

    public func withApplied<Value, Failure: AggregateError & ClassifyingError>(to scope: Scope? = nil, _ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        let (outcome, restored) = try Failure.catching { try applied(to: scope, body) }
        return try outcome.joined(with: restored.map { failure in Failure(failure) })
    }

    @_disfavoredOverload public func withApplied<Value, Failure: Error>(to scope: Scope? = nil, _ body: () throws(Failure) -> Value) throws(any Error) -> Value {
        let (outcome, restored) = try applied(to: scope, body)
        return try outcome.joined(classifyingWith: restored)
    }

    private func applied<Value, Failure: Error>(to scope: Scope?, _ body: () throws(Failure) -> Value) throws(Errno) -> (outcome: Result<Value, Failure>, restored: FileError?) {
        let (type, inherent, value) = codes
        return try (scope ?? inherent).reserving { scope throws(Errno) in
            let previous = try fileCall { getiopolicy_np(type, scope) }
            _ = try fileCall { setiopolicy_np(type, scope, value) }
            let outcome = Result(catching: body)
            let restored = Errno.failure { () throws(Errno) in _ = try fileCall { setiopolicy_np(type, scope, previous) } }
            return (outcome, restored.map { cause in .system(cause, at: nil) })
        }
    }
}

extension IOPolicy.Scope {
    fileprivate func reserving<Value>(_ operation: (Int32) throws(Errno) -> Value) throws(Errno) -> Value {
        switch self {
        case .thread: return try operation(IOPOL_SCOPE_THREAD)
        case .process:
            var thread: UInt64 = 0
            let status = try fileCall { unsafe pthread_threadid_np(nil, &thread) }
            try Errno.require(status == 0, Errno(rawValue: status))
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
