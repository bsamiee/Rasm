internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public enum GPUFault: Comparable, Sendable {
    case displaced
    case outOfMemory
    case `internal`
    case timedOut
    case invalidAccess
    case refused

    private static let maximumDepth = 4

    public init(_ error: any Error) { self = Self.reasons(of: error, within: Self.maximumDepth).max() ?? .internal }

    private static func reasons(of error: any Error, within depth: Int) -> [Self] {
        let causes = depth > 0 ? error.underlyingErrors : []
        return causes.isEmpty ? [reason(error as NSError)] : causes.flatMap { reasons(of: $0, within: depth - 1) }
    }

    private static func reason(_ error: NSError) -> Self {
        switch (error.domain, error.code) {
        case ("IOGPUCommandQueueErrorDomain", 2), ("IOGPUCommandQueueErrorDomain", 3), ("IOGPUCommandQueueErrorDomain", 14): .timedOut
        case ("IOGPUCommandQueueErrorDomain", 4): .refused
        case ("IOGPUCommandQueueErrorDomain", 5), ("IOGPUCommandQueueErrorDomain", 0x10A): .displaced
        case ("IOGPUCommandQueueErrorDomain", 8): .outOfMemory
        case ("IOGPUCommandQueueErrorDomain", 9...11), ("IOGPUCommandQueueErrorDomain", 16...17): .invalidAccess
        case (MTL4CommandQueueError.errorDomain, MTL4CommandQueueError.Code.timeout.rawValue): .timedOut
        case (MTL4CommandQueueError.errorDomain, MTL4CommandQueueError.Code.outOfMemory.rawValue): .outOfMemory
        case (MTL4CommandQueueError.errorDomain, MTL4CommandQueueError.Code.notPermitted.rawValue), (MTL4CommandQueueError.errorDomain, MTL4CommandQueueError.Code.accessRevoked.rawValue): .refused
        default: .internal
        }
    }
}
