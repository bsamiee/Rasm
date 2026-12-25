public import CasePaths
public import Concurrency
public import Encoding

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @DomainError public enum DiskError: CancellableError, Equatable {
    case unavailable
    case absent(Disk.ID)
    case refused(Disk.ID, Disk.Refusal)
    case cancelled
}
