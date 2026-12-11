internal import Darwin
internal import Synchronization
package import System

// --- [CONSTANTS] -----------------------------------------------------------------------

private let processPolicyLock = Mutex<Void>(())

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
        try processPolicyLock.withLock { _ throws(Errno) in
            guard setiopolicy_np(type, IOPOL_SCOPE_PROCESS, value) == 0 else { throw Errno(rawValue: errno) }
        }
    }

    package func withApplied<Value, Failure: Error>(_ body: () throws(Failure) -> sending Value) throws(Errno) -> (value: Result<Value, Failure>, restored: Errno?) {
        let (type, scope, value) = codes
        func capture() -> sending Result<Value, Failure> {
            do throws(Failure) { return .success(try body()) } catch { return .failure(error) }
        }
        func execute() throws(Errno) -> sending (value: Result<Value, Failure>, restored: Errno?) {
            let previous: Int32 = getiopolicy_np(type, scope)
            guard previous != -1 else { throw Errno(rawValue: errno) }
            if case .disk(let priority) = self, priority != .default, priority != .passive, qos_class_self() != QOS_CLASS_UNSPECIFIED { throw .invalidArgument }
            guard setiopolicy_np(type, scope, value) == 0 else { throw Errno(rawValue: errno) }
            let outcome = capture()
            return (outcome, setiopolicy_np(type, scope, previous) == 0 ? nil : Errno(rawValue: errno))
        }
        return scope == IOPOL_SCOPE_PROCESS
            ? try processPolicyLock.withLock { _ throws(Errno) in try execute() }
            : try execute()
    }
}
