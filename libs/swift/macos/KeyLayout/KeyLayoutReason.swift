public import Darwin
public import Errors
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorReason
public enum KeyLayoutReason {
    case absent
    case corrupt(NSError)
    case carbon(OSStatus)
}

extension DomainError where Reason == KeyLayoutReason {
    public init(subject: String, osStatus: OSStatus) {
        self.init(subject: subject, reason: .carbon(osStatus))
    }
}
