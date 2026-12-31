internal import Foundation
internal import Metal
internal import SchedulingLayout
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class EndlessFailure: CustomNSError, Sendable {
    static let errorDomain = "MTL4CommandQueueErrorDomain"

    var errorCode: Int { 1 }
    var errorUserInfo: [String: Any] { [NSUnderlyingErrorKey: self] }
}

extension NSError {
    fileprivate static let missingFile = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoSuchFile.rawValue)

    fileprivate static func classic(_ code: Int) -> NSError { NSError(domain: MTLCommandBufferError.errorDomain, code: code) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct GPUFaultTests {
    @Test(
        arguments: [
            (.gpu(2), .timedOut), (.gpu(3), .timedOut), (.gpu(14), .timedOut), (.gpu(5), .displaced), (.metal(1, .metal(3, .driver(8))), .outOfMemory),
            (.metal(1, .metal(2, .driver(11))), .invalidAccess), (.metal(1, .metal(2, .driver(17))), .invalidAccess), (.metal(1, .metal(5, .driver(4))), .refused), (.metal(1, .metal(5)), .refused),
            (.metal(1), .timedOut), (.metal(1, .gpu(5), .gpu(3), .gpu(5)), .timedOut), (.metal(1, .gpu(5), .gpu(5)), .displaced), (.metal(1, .driver(5), .driver(8), .metal(2)), .refused),
            (.metal(1, .missingFile, .driver(5)), .displaced), (.metal(1, .classic(-1), .driver(5)), .internal)
        ] as [(NSError, GPUFault)]) func readsTheWorstReasonBehindAnOuterTimeout(_ reported: NSError, _ fault: GPUFault)
    { #expect(GPUFault(reported) == fault) }

    @Test(arguments: [(.classic(3), .invalidAccess), (.metal(3), .outOfMemory), (.classic(2), .timedOut), (.metal(2), .refused)] as [(NSError, GPUFault)]) func aCodeMeansWhatItsOwnQueueSaysItDoes(
        _ reported: NSError, _ fault: GPUFault
    ) { #expect(GPUFault(reported) == fault) }

    @Test func endsOnAnErrorThatNamesItselfAsItsCause() { #expect(GPUFault(EndlessFailure()) == .timedOut) }

    @Test(
        arguments: [
            (.operationFailed(.failed, .missingFile), nil, false), (.operationFailed(.failed, .gpu(11)), .invalidAccess, true),
            (.operationFailed(.interrupted, .metal(1, .missingFile, .driver(5))), .displaced, false), (.operationFailed(.timed_out, .metal(1, .missingFile, .driver(5))), .timedOut, true)
        ] as [(RenderingError, GPUFault?, Bool)]) func anOperationCanRunAgainUnlessTheGPUFoundItAtFault(_ error: RenderingError, _ fault: GPUFault?, _ isFinal: Bool)
    {
        #expect(error.gpuFault == fault)
        #expect(error.refusesResubmission == isFinal)
    }
}
