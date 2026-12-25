public import CasePaths
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum HandlePoolError: Hashable {
    case mismatchedPool(expected: UInt64, actual: UInt64)
    case missingHandle(index: UInt32, generation: UInt32)
    case capacityExhausted(limit: Int)
}
