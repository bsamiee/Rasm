internal import Foundation
@unsafe @preconcurrency internal import Metal

// --- [FIXTURES] ------------------------------------------------------------------------

final class Memory: NSObject, MTLAllocation, Sendable {
    let allocatedSize: Int

    init(_ size: Int = 1) { allocatedSize = size }
}
