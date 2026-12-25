internal import Foundation
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

struct SoftwareUpdateTests {
    @Test(arguments: [
        ("SUSparkleErrorDomain", 1001, false), ("SUSparkleErrorDomain", 4007, false), ("SUSparkleErrorDomain", 4008, false), ("SUSparkleErrorDomain", 3001, true), (NSURLErrorDomain, 1001, true),
        (NSURLErrorDomain, NSURLErrorTimedOut, true)
    ]) func aCheckFailsUnlessItsEndIsAnAnswer(domain: String, code: Int, isFailure: Bool) {
        let failure = SoftwareUpdate.failure(NSError(domain: domain, code: code))
        #expect((failure != nil) == isFailure)
    }
}
