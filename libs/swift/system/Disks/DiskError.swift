public import CasePaths
public import Concurrency
public import Encoding
public import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum DiskError: CancellableError, Hashable {
    case unavailable
    case invalidPath(URL)
    case fileSystem(URL, Errno)
    case resourceValues(URL, NSError)
    case registry(Disk.ID, Errno)
    case absent(Disk.ID)
    case unreadable(Disk.ID)
    case refused(Disk.ID, Disk.Refusal)
    case timedOut(Disk.ID?)
    case cancelled
}
