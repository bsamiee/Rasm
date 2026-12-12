public import Errors
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorReason public enum KeyLayoutReason {
    case absent
    case corrupt(NSError)
    case carbon(OSStatus)
}

extension DomainError where Reason == KeyLayoutReason {
    static func checking<Value>(subject: @autoclosure () -> String, _ call: (inout Value?) -> OSStatus) throws(Self) -> Value {
        var output: Value?
        let status = call(&output)
        return switch output {
        case let value? where status == noErr: value
        case _?, nil: throw Self(subject: subject(), reason: .carbon(status))
        }
    }
}
