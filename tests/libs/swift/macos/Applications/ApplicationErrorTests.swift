import CustomDump
import Foundation
import Security
import System
import Testing

@testable import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let unsigned = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecCSUnsigned))
private let foreign = NSError(domain: "com.example.custom", code: Int(ENOENT))

private let failures: [(failure: NSError, reason: ApplicationError)] = [
    (NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)), .system(.noSuchFileOrDirectory)), (unsigned, .security(SecurityStatus(errSecCSUnsigned), unsigned)), (foreign, .foundation(foreign))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct ApplicationErrorTests {
    @Test(arguments: failures) func readsAStatusInTheDomainThatStatesIt(failure: NSError, reason: ApplicationError) { expectNoDifference(ApplicationError(security: failure), reason) }
}
