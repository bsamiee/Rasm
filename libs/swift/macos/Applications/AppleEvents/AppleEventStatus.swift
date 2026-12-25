public import CoreServices.AE
public import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct AppleEventStatus: StatusCode {
    public static let errorDomain = NSOSStatusErrorDomain

    @Init(label: "_") public let code: OSStatus
    @Init(default: nil) public let cause: NSError?

    public var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: name].merging(cause.map { [NSUnderlyingErrorKey: $0] } ?? [:]) { name, _ in name } }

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
