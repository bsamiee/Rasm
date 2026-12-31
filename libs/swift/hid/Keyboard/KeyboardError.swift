public import CasePaths
public import CoreHID
internal import CoreServices.CarbonCore
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum KeyboardError: Equatable {
    case unmapped(KeyChord)
    case symbolicHotKeys(Int32)
    case eventHandler(Int32)
    case hotKeyRegistration(SystemShortcut, Int32)
    case sharingConflict(SystemShortcut)
    case inputSource(id: String, Int32)
    case keyboards
    case keyboard(UInt64)
    case mappingConflict(HIDUsage?)
    case malformedMapping(HIDUsage?)
    case mappingUnavailable
    indirect case mappingReadback(previous: [HIDUsage: [HIDUsage]], cause: Self)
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
