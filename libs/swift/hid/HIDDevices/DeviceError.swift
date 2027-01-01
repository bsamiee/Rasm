public import CasePaths
public import Concurrency
public import CoreHID
public import Encoding
public import Foundation
private import IOKit

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum DeviceError: AggregateError, CancellableError, ClassifyingError, Equatable {
    case cancelled
    case deadline
    case busy
    case closed
    case excluded
    case openFailed
    case closePending(@Sendable () async throws(DeviceError) -> Void)
    case accessChanged(HIDConnection.Event)
    case inputLost
    case staleTarget
    case unsupportedRoute
    case unsupportedReport
    case missingFeature(UInt16)
    case malformed(Data, offset: Int)
    case unexpectedReply(HIDReport)
    case refused(HIDReport)
    case ambiguousReply
    case unanswered
    case conflict
    case profile([HIDPP.Profile.Issue])
    case ioKit(Int32)
    case coreHID(HIDDeviceError)
    case underlying(any Error)
    indirect case transaction(HIDConnection.Write, cause: Self)
    indirect case cleanup(lastWrite: HIDConnection.Write, cause: Self)
    case aggregate([Self])

    public init(classifying error: any Error) {
        self =
            switch error {
            case let failure as Self: failure
            case is CancellationError: .cancelled
            case let failure as HIDDeviceError: .coreHID(failure)
            default: .underlying(error)
            }
    }

    var stage: Self {
        switch self {
        case .transaction(_, let cause): cause
        default: self
        }
    }

    var revokesAccess: Bool {
        switch self {
        case .closed, .excluded, .accessChanged: true
        default: false
        }
    }

    var isUnresolved: Bool {
        switch self {
        case .ioKit(kIOReturnTimeout), .ioKit(kIOReturnAborted), .ioKit(kIOReturnNotResponding), .ioKit(kIOReturnNoDevice), .ioKit(kIOReturnOffline): true
        case .ioKit(kIOReturnIOError), .ioKit(kIOReturnDeviceError), .coreHID(.ioError), .coreHID(.deviceError): true
        case .coreHID(.unknown(let status)): Self.ioKit(status).isUnresolved
        case .coreHID(.timeout), .coreHID(.aborted), .coreHID(.notResponding), .cancelled, .deadline, .unanswered, .staleTarget, .inputLost: true
        default: revokesAccess
        }
    }

    public static func == (left: Self, right: Self) -> Bool { left.reason == right.reason }
}
