public import Errors
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorReason public enum KeyLayoutReason {
    case absent
    case corrupt(NSError)
    case carbon(OSStatus)
}
