internal import CustomDump
internal import Darwin
internal import Errors
internal import Foundation
internal import Processes
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ProcessErrorTests {
    @Test
    func bridgesAMachStatusAsItsUnderlyingError() {
        let status = Processes.MachStatus(KERN_INVALID_ARGUMENT)
        let bridged = DomainError<ProcessReason>(subject: "host_statistics64", reason: .mach(status)) as NSError
        let cause = bridged.underlyingErrors.first as NSError?
        expectNoDifference(cause.map { cause in [cause.domain, String(cause.code)] }, [NSMachErrorDomain, String(KERN_INVALID_ARGUMENT)])
        expectNoDifference(cause?.localizedDescription, status.name)
        expectNoDifference(formatErrorFact(status), status.name)
    }

    @Test
    func retainsTheProcessErrorTagAndReason() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let error = DomainError<ProcessReason>(subject: "child", reason: .cancelled)
        expectNoDifference((error as NSError).domain, "ProcessError")
        expectNoDifference(
            String(decoding: try encoder.encode(error), as: UTF8.self),
            #"{"_tag":"ProcessError","message":"child cancelled","reason":"cancelled","subject":"child","values":[]}"#,
        )
    }
}
