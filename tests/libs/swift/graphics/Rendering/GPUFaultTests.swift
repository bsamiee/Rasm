internal import Foundation
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class EndlessFailure: CustomNSError, Sendable {
    static let errorDomain = "MTL4CommandQueueErrorDomain"

    var errorCode: Int { 1 }
    var errorUserInfo: [String: Any] { [NSUnderlyingErrorKey: self] }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct GPUFaultTests {
    @Test(
        arguments: [
            (.gpu(2), .timedOut), (.gpu(3), .timedOut), (.gpu(14), .timedOut), (.gpu(5), .displaced), (.metal(1, .metal(3, .driver(8))), .outOfMemory),
            (.metal(1, .metal(2, .driver(11))), .invalidAccess), (.metal(1, .metal(2, .driver(17))), .invalidAccess), (.metal(1, .metal(5, .driver(4))), .refused), (.metal(1, .metal(5)), .refused),
            (.metal(1), .timedOut), (.metal(1, .gpu(5), .gpu(3), .gpu(5)), .timedOut), (.metal(1, .gpu(5), .gpu(5)), .displaced)
        ] as [(NSError, GPUFault)]) func readsTheWorstReasonBehindAnOuterTimeout(_ reported: NSError, _ fault: GPUFault)
    { #expect(GPUFault(reported) == fault) }

    @Test func endsOnAnErrorThatNamesItselfAsItsCause() { #expect(GPUFault(EndlessFailure()) == .timedOut) }
}
