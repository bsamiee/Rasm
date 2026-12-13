public import CasePaths
public import Encoding
internal import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@DomainError public struct ContainerError: Equatable, Hashable {
    @CasePathable public enum Reason: Equatable, Hashable {
        case mismatchedPool(expected: UInt64, actual: UInt64)
        case missingHandle(index: UInt32, generation: UInt32)
        case capacityExhausted(limit: Int)
    }
}
