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

    private enum Disposition {
        case cancelled, revoked, interrupted, retry, unresolved, absent, rejected

        var losesAccess: Bool { self == .revoked || self == .interrupted }
        var uncertain: Bool { losesAccess || self == .cancelled || self == .unresolved }
        var retryable: Bool { self == .interrupted || self == .retry || self == .unresolved }
        var expected: Bool { self == .cancelled || self == .revoked }
    }

    private var disposition: Disposition {
        switch self {
        case .cancelled: .cancelled
        case .closed, .excluded: .revoked
        case .accessChanged: .interrupted
        case .openFailed, .busy: .retry
        case .missingFeature, .unsupportedRoute: .absent
        case .ioKit(kIOReturnTimeout), .ioKit(kIOReturnAborted), .ioKit(kIOReturnNotResponding), .ioKit(kIOReturnNoDevice), .ioKit(kIOReturnOffline), .ioKit(kIOReturnIOError),
            .ioKit(kIOReturnDeviceError), .coreHID(.ioError), .coreHID(.deviceError), .coreHID(.timeout), .coreHID(.aborted), .coreHID(.notResponding), .deadline, .unanswered, .staleTarget,
            .inputLost:
            .unresolved
        case .coreHID(.unknown(let status)): Self.ioKit(status).disposition
        case .unsupportedReport, .malformed, .unexpectedReply, .refused, .ambiguousReply, .conflict, .profile, .ioKit, .coreHID, .underlying, .transaction, .cleanup, .aggregate: .rejected
        }
    }

    public var isMissingFeature: Bool { errors.allSatisfy { $0.stage.disposition == .absent } }
    var stage: Self { self[case: \.transaction]?.cause ?? self }
    var unexpected: Self? { Self(errors.map { $0.stage.disposition.expected ? nil : $0 }) }
    var isTransient: Bool { errors.allSatisfy { $0.stage.disposition.retryable } }
    var revokesAccess: Bool { disposition.losesAccess }
    var isUnresolved: Bool { disposition.uncertain }

    public static func == (left: Self, right: Self) -> Bool { left.reason == right.reason }
}
