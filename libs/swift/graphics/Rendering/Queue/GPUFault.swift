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

    public init(_ error: any Error) { self = Self(recognizing: error) ?? .internal }

    init?(recognizing error: any Error) {
        let causes = error.causes(maximumDepth: .max)
        let parents = Set(causes.compactMap(\.parent))
        let leaves = causes.indices.lazy.filter { !parents.contains($0) }
        switch leaves.compactMap({ Self.reason(causes[$0].error as NSError) }).max() {
        case let reason?: self = reason
        case nil: return nil
        }
    }

    private static func reason(_ error: NSError) -> Self? {
        switch error.domain {
        case MTL4CommandQueueError.errorDomain:
            switch MTL4CommandQueueError.Code(rawValue: error.code) {
            case .timeout: .timedOut
            case .outOfMemory: .outOfMemory
            case .notPermitted, .accessRevoked: .refused
            default: .internal
            }
        case MTLCommandBufferError.errorDomain:
            switch MTLCommandBufferError.Code.RawValue(exactly: error.code).flatMap(MTLCommandBufferError.Code.init(rawValue:)) {
            case .timeout: .timedOut
            case .outOfMemory: .outOfMemory
            case .notPermitted, .accessRevoked: .refused
            case .pageFault, .invalidResource: .invalidAccess
            default: .internal
            }
        case "IOGPUCommandQueueErrorDomain":
            switch error.code {
            case 2, 3, 14: .timedOut
            case 4: .refused
            case 5, 0x10A: .displaced
            case 8: .outOfMemory
            case 9...11, 16...17: .invalidAccess
            default: .internal
            }
        default: nil
        }
    }
}
