public import CoreServices.AE
public import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct AppleEventStatus: StatusCode {
    public static let errorDomain = NSOSStatusErrorDomain

    @Init(label: "_") public let code: OSStatus
    @Init(default: nil) public let cause: NSError?

    public var errorUserInfo: [String: Any] {
        let fields: [String: Any?] = [NSLocalizedDescriptionKey: name, NSUnderlyingErrorKey: cause]
        return fields.compactMapValues(\.self)
    }

    public var name: String {
        switch code {
        case noErr: "noErr"
        case OSStatus(resNotFound): "resNotFound"
        case OSStatus(procNotFound): "procNotFound"
        case OSStatus(connectionInvalid): "connectionInvalid"
        case OSStatus(errAECoercionFail): "errAECoercionFail"
        case OSStatus(errAEDescNotFound): "errAEDescNotFound"
        case OSStatus(errAECorruptData): "errAECorruptData"
        case OSStatus(errAEWrongDataType): "errAEWrongDataType"
        case OSStatus(errAENotAEDesc): "errAENotAEDesc"
        case OSStatus(errAEBadListItem): "errAEBadListItem"
        case OSStatus(errAENewerVersion): "errAENewerVersion"
        case OSStatus(errAENotAppleEvent): "errAENotAppleEvent"
        case OSStatus(errAEEventNotHandled): "errAEEventNotHandled"
        case OSStatus(errAEReplyNotValid): "errAEReplyNotValid"
        case OSStatus(errAEUnknownSendMode): "errAEUnknownSendMode"
        case OSStatus(errAEWaitCanceled): "errAEWaitCanceled"
        case OSStatus(errAETimeout): "errAETimeout"
        case OSStatus(errAENoUserInteraction): "errAENoUserInteraction"
        case OSStatus(errAENotASpecialFunction): "errAENotASpecialFunction"
        case OSStatus(errAEParamMissed): "errAEParamMissed"
        case OSStatus(errAEUnknownAddressType): "errAEUnknownAddressType"
        case OSStatus(errAEHandlerNotFound): "errAEHandlerNotFound"
        case OSStatus(errAEReplyNotArrived): "errAEReplyNotArrived"
        case OSStatus(errAEIllegalIndex): "errAEIllegalIndex"
        case OSStatus(errAEImpossibleRange): "errAEImpossibleRange"
        case OSStatus(errAEWrongNumberArgs): "errAEWrongNumberArgs"
        case OSStatus(errAEAccessorNotFound): "errAEAccessorNotFound"
        case OSStatus(errAENoSuchLogical): "errAENoSuchLogical"
        case OSStatus(errAEBadTestKey): "errAEBadTestKey"
        case OSStatus(errAENotAnObjSpec): "errAENotAnObjSpec"
        case OSStatus(errAENoSuchObject): "errAENoSuchObject"
        case OSStatus(errAENegativeCount): "errAENegativeCount"
        case OSStatus(errAEEmptyListContainer): "errAEEmptyListContainer"
        case OSStatus(errAEUnknownObjectType): "errAEUnknownObjectType"
        case OSStatus(errAERecordingIsAlreadyOn): "errAERecordingIsAlreadyOn"
        case OSStatus(errAEReceiveTerminate): "errAEReceiveTerminate"
        case OSStatus(errAEReceiveEscapeCurrent): "errAEReceiveEscapeCurrent"
        case OSStatus(errAEEventFiltered): "errAEEventFiltered"
        case OSStatus(errAEDuplicateHandler): "errAEDuplicateHandler"
        case OSStatus(errAEStreamBadNesting): "errAEStreamBadNesting"
        case OSStatus(errAEStreamAlreadyConverted): "errAEStreamAlreadyConverted"
        case OSStatus(errAEDescIsNull): "errAEDescIsNull"
        case OSStatus(errAEBuildSyntaxError): "errAEBuildSyntaxError"
        case OSStatus(errAEBufferTooSmall): "errAEBufferTooSmall"
        case OSStatus(errAETargetAddressNotPermitted): "errAETargetAddressNotPermitted"
        case OSStatus(errAEEventNotPermitted): "errAEEventNotPermitted"
        case OSStatus(errAEEventWouldRequireUserConsent): "errAEEventWouldRequireUserConsent"
        case OSStatus(errOSAScriptError): "errOSAScriptError"
        case OSStatus(errAEEventFailed): "errAEEventFailed"
        case OSStatus(errAETypeError): "errAETypeError"
        case OSStatus(errAEBadKeyForm): "errAEBadKeyForm"
        case OSStatus(errAENotModifiable): "errAENotModifiable"
        case OSStatus(errAEPrivilegeError): "errAEPrivilegeError"
        case OSStatus(errAEReadDenied): "errAEReadDenied"
        case OSStatus(errOSACantAssign): "errOSACantAssign"
        case OSStatus(errAEIndexTooLarge): "errAEIndexTooLarge"
        case OSStatus(errAENotAnElement): "errAENotAnElement"
        case OSStatus(errAECantSupplyType): "errAECantSupplyType"
        case OSStatus(errAECantHandleClass): "errAECantHandleClass"
        case OSStatus(errAEInTransaction): "errAEInTransaction"
        case OSStatus(errAENoSuchTransaction): "errAENoSuchTransaction"
        case OSStatus(errAENoUserSelection): "errAENoUserSelection"
        case OSStatus(errAENotASingleObject): "errAENotASingleObject"
        case OSStatus(errAECantUndo): "errAECantUndo"
        case OSStatus(errAELocalOnly): "errAELocalOnly"
        case OSStatus(errAENotAnEnumMember): "errAENotAnEnumMember"
        case OSStatus(errAECantPutThatThere): "errAECantPutThatThere"
        case OSStatus(errAEPropertiesClash): "errAEPropertiesClash"
        default: String(code)
        }
    }
}
