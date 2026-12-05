import Darwin
import Dispatch
package import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let processPolicyQueue = DispatchQueue(label: String(reflecting: IOPolicy.self))

// --- [MODELS] --------------------------------------------------------------------------

package enum IOPolicy: Hashable, Sendable {
    package enum Priority: Hashable, Sendable {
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

    var codes: (type: Int32, scope: Int32, value: Int32) {
        switch self {
            case .disk(let priority): (IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, priority.value)
            case .updatesAccessTimes(let updates): (IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, updates ? IOPOL_ATIME_UPDATES_DEFAULT : IOPOL_ATIME_UPDATES_OFF)
            case .materializesDatalessFiles(true?): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_ON)
            case .materializesDatalessFiles(false?): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            case .materializesDatalessFiles(nil): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)
            case .resolvesTriggers(let resolves): (IOPOL_TYPE_VFS_TRIGGER_RESOLVE, IOPOL_SCOPE_PROCESS, resolves ? IOPOL_VFS_TRIGGER_RESOLVE_DEFAULT : IOPOL_VFS_TRIGGER_RESOLVE_OFF)
            case .forcesNoDataVolume(let forces):
                (IOPOL_TYPE_VFS_STATFS_NO_DATA_VOLUME, IOPOL_SCOPE_PROCESS, forces ? IOPOL_VFS_STATFS_FORCE_NO_DATA_VOLUME : IOPOL_VFS_STATFS_NO_DATA_VOLUME_DEFAULT)
            case .ignoresContentProtection(let ignores):
                (IOPOL_TYPE_VFS_CONTENT_PROTECTION, IOPOL_SCOPE_PROCESS, ignores ? IOPOL_VFS_CONTENT_PROTECTION_IGNORE : IOPOL_VFS_CONTENT_PROTECTION_DEFAULT)
        }
    }

    package func apply() throws(Errno) {
        let (type, _, value) = codes
        try processPolicyQueue.sync { () -> Result<Void, Errno> in
            setiopolicy_np(type, IOPOL_SCOPE_PROCESS, value) == 0 ? .success(()) : .failure(Errno(rawValue: errno))
        }
        .get()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func withIOPolicy<Value, Failure: Error>(_ policy: IOPolicy, _ body: () throws(Failure) -> Value) throws(Errno) -> (value: Result<Value, Failure>, restored: Errno?) {
    let (type, scope, value) = policy.codes
    func execute() -> Result<(value: Result<Value, Failure>, restored: Errno?), Errno> {
        let previous: Int32 = getiopolicy_np(type, scope)
        guard previous != -1 else { return .failure(Errno(rawValue: errno)) }
        if case .disk(let priority) = policy, priority != .default, priority != .passive, qos_class_self() != QOS_CLASS_UNSPECIFIED { return .failure(.invalidArgument) }
        guard setiopolicy_np(type, scope, value) == 0 else { return .failure(Errno(rawValue: errno)) }
        let outcome: Result<Value, Failure> = Result(catching: body)
        return .success((outcome, setiopolicy_np(type, scope, previous) == 0 ? nil : Errno(rawValue: errno)))
    }
    return try (scope == IOPOL_SCOPE_PROCESS ? processPolicyQueue.sync(execute: execute) : execute()).get()
}
