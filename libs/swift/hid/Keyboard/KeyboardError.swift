public import Encoding
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct KeyboardError: DomainError {
    @ErrorReason public enum Reason {
        case absent
        case mismatchedLayout
        case corrupt(NSError)
        case carbon(OSStatus)
        case ioKit(OSStatus)
    }
}

extension KeyboardError {
    static func checking<Value>(subject: @autoclosure () -> String, _ call: (inout Value?) -> OSStatus) throws(Self) -> Value {
        var output: Value?
        let status = call(&output)
        return switch output {
        case let value? where status == noErr: value
        case nil where status == noErr: throw Self(subject: subject(), reason: .absent)
        case _?, nil: throw Self(subject: subject(), reason: .carbon(status))
        }
    }

    var carbonStatus: OSStatus {
        switch reason {
        case .carbon(let status): status
        case .absent, .mismatchedLayout, .corrupt, .ioKit: OSStatus(paramErr)
        }
    }
}
