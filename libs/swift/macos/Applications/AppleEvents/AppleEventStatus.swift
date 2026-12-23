public import CoreServices.AE
public import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@ErrorStorage(OSStatus.self, domain: NSOSStatusErrorDomain) public struct AppleEventStatus: StatusCode {
    public var name: String {
        switch code {
        case noErr: "noErr"
        case OSStatus(resNotFound): "resNotFound"
        case OSStatus(procNotFound): "procNotFound"
        case OSStatus(connectionInvalid): "connectionInvalid"
        case OSStatus(errAECoercionFail): "errAECoercionFail"
        case OSStatus(errAEDescNotFound): "errAEDescNotFound"
        case OSStatus(errAEWrongDataType): "errAEWrongDataType"
        case OSStatus(errAENotAEDesc): "errAENotAEDesc"
        case OSStatus(errAEEventNotHandled): "errAEEventNotHandled"
        case OSStatus(errAEWaitCanceled): "errAEWaitCanceled"
        case OSStatus(errAETimeout): "errAETimeout"
        case OSStatus(errAEParamMissed): "errAEParamMissed"
        case OSStatus(errAEEventNotPermitted): "errAEEventNotPermitted"
        case OSStatus(errAEEventWouldRequireUserConsent): "errAEEventWouldRequireUserConsent"
        case OSStatus(errAETargetAddressNotPermitted): "errAETargetAddressNotPermitted"
        default: String(code)
        }
    }
}
