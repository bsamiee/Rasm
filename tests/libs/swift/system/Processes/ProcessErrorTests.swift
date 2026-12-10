import CustomDump
import Errors
import Foundation
import Processes
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ProcessErrorTests {
    @Test
    func bridgesAMachStatusAsItsUnderlyingError() {
        let bridged = ProcessError(subject: "host_statistics64", reason: .mach(MachStatus(KERN_INVALID_ARGUMENT))) as NSError
        let cause = bridged.underlyingErrors.first as NSError?
        expectNoDifference(cause.map { cause in [cause.domain, String(cause.code)] }, [NSMachErrorDomain, String(KERN_INVALID_ARGUMENT)])
    }
}
