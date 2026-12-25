public import CasePaths
public import CoreHID
internal import CoreServices.CarbonCore
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum KeyboardError: Equatable {
    case unmapped(KeyChord)
    case symbolicHotKeys(OSStatus)
    case eventHandler(OSStatus)
    case hotKeyRegistration(SystemShortcut, OSStatus)
    case sharingConflict(SystemShortcut)
    case keyboards
    case keyboard(UInt64)
    case mappingConflict(HIDUsage?)
    case malformedMapping(HIDUsage?)
    case mappingRefused
}

extension KeyboardError {
    static func checking<Value>(as failure: (OSStatus) -> Self, _ call: (inout Value?) -> OSStatus) throws(Self) -> Value {
        var output: Value?
        let status = call(&output)
        return switch (output, status) {
        case (let value?, noErr): value
        case (nil, noErr): throw failure(OSStatus(paramErr))
        case (_, let status): throw failure(status)
        }
    }
}
