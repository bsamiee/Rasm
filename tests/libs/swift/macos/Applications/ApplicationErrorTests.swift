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

private let securityFailures: [(failure: NSError, reason: SecurityError)] = [
    (NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)), .system(.noSuchFileOrDirectory)), (unsigned, .status(SecurityStatus(errSecCSUnsigned), unsigned)), (foreign, .foundation(foreign))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct ApplicationErrorTests {
    @Test(arguments: securityFailures) func readsSecurityStatusInItsDomain(failure: NSError, reason: SecurityError) { expectNoDifference(SecurityError(failure), reason) }

    @Test func oneStatusMeansWhatItsBoundaryAsked() {
        let status = OSStatus(errAETimeout)
        let failure = NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        expectNoDifference(
            [ApplicationError(failure), ApplicationError(sending: failure), ApplicationError(SecurityError(failure))],
            [.foundation(failure), .unanswered(AppleEventStatus(status)), .security(.status(SecurityStatus(status), failure))])
    }

    @Test func aCancelledSecurityCallCancelsItsCaller() {
        expectNoDifference([ApplicationError(SecurityError.cancelled), ApplicationError(SecurityError(CancellationError()))], [.cancelled, .cancelled])
        expectNoDifference(SecurityError(errSecErrnoBase + ESRCH), .system(.noSuchProcess))
    }
}
