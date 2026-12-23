public import CasePaths
public import CoreGraphics
internal import CoreServices.CarbonCore
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@ErrorStorage public struct KeyboardError: DomainError {
    @CasePathable @ErrorReason public enum Reason {
        case unmapped(KeyChord)
        case noInputSource
        case corruptLayout(String?, DecodingError)
        case mismatchedDeadKey
        case translation(CGKeyCode, OSStatus)
        case symbolicHotKeys(OSStatus)
        case corruptSymbolicHotKeys(DecodingError)
        case eventHandler(OSStatus)
        case hotKeyRegistration(SystemShortcut, OSStatus)
        case hotKeyRemoval(SystemShortcut, OSStatus)
        case sharingConflict(SystemShortcut)
        case bufferCapacity(Int)
        case keyboardServices
        case keyboardService(UserKeyMappings.KeyboardService.ID)
        case mappingConflict(HIDKeyUsage)
        case malformedMapping(HIDKeyUsage?)
        case mappingReplacement(OSStatus)
    }
}

extension KeyboardError {
    static func checking<Value>(as reason: (OSStatus) -> Reason, _ call: (inout Value?) -> OSStatus) throws(Self) -> Value {
        var output: Value?
        let status = call(&output)
        return switch (output, status) {
        case (let value?, noErr): value
        case (nil, noErr): throw Self(reason(OSStatus(paramErr)))
        case (_, let failure): throw Self(reason(failure))
        }
    }
}
