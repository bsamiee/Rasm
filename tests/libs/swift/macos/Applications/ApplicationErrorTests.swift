internal import CoreServices.AE
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Security
internal import System
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let foreign = NSError(domain: "com.example.custom", code: Int(ENOENT))
private let unsigned = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecCSUnsigned))

private let securityFailures: [(failure: NSError, reason: ApplicationError)] = [
    (NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)), .system(.noSuchFileOrDirectory)), (unsigned, .security(SecurityStatus(errSecCSUnsigned), unsigned)), (foreign, .foundation(foreign))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct ApplicationErrorTests {
    @Test(arguments: securityFailures) func readsSecurityStatusInItsDomain(failure: NSError, reason: ApplicationError) { expectNoDifference(ApplicationError(security: failure), reason) }

    @Test func oneStatusMeansWhatItsBoundaryAsked() {
        let status = OSStatus(errAETimeout)
        let failure = NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        expectNoDifference(
            [ApplicationError(failure), ApplicationError(sending: failure), ApplicationError(security: failure)],
            [.foundation(failure), .unanswered(AppleEventStatus(status)), .security(SecurityStatus(status), failure)])
    }
}
