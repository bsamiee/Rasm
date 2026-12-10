public import Darwin
public import Errors
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct KeyLayoutError: ModuleError, Equatable {
    @ErrorReason
    public enum Reason {
        case absent
        case corrupt(NSError)
        case carbon(OSStatus)
    }

    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    public init(subject: String, osStatus: OSStatus) {
        self.init(subject: subject, reason: .carbon(osStatus))
    }
}
