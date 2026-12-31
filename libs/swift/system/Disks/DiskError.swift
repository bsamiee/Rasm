public import CasePaths
public import Concurrency
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum DiskError: CancellableError, Equatable {
    case unavailable
    case invalidPath(URL)
    case absent(Disk.ID)
    case unreadable(Disk.ID)
    case refused(Disk.ID, Disk.Refusal)
    case cancelled
}
