internal import CustomDump
internal import Darwin
internal import Encoding
internal import Foundation
internal import Processes
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct ProcessErrorTests {
    @Test func bridgesAMachStatusAsItsUnderlyingError() {
        let status = MachStatus(KERN_INVALID_ARGUMENT)
        let bridged = ProcessError(.mach(status)) as NSError
        let cause = bridged.underlyingErrors.first as NSError?
        expectNoDifference(cause.map { cause in [cause.domain, String(cause.code)] }, [NSMachErrorDomain, String(KERN_INVALID_ARGUMENT)])
        expectNoDifference(cause?.localizedDescription, status.name)
        expectNoDifference(formatErrorFact(status), status.name)
    }

    @Test func retainsTheProcessErrorTagAndReason() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let error = ProcessError(.cancelled)
        expectNoDifference((error as NSError).domain, ProcessError.errorTag)
        expectNoDifference(String(decoding: try encoder.encode(error), as: UTF8.self), #"{"_tag":"\#(ProcessError.errorTag)","message":"cancelled","reason":"cancelled","values":[]}"#)
    }
}
