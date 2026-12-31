public import CasePaths
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum TrackpadError: AggregateError, Equatable {
    case unavailable
    case listingFailed
    case deviceNotFound(UInt64)

    case alreadyStreaming
    case closePending
    case registrationFailed
    case startFailed(Int32)

    case actuatorOpenFailed(Int32)
    case actuationFailed(Int32)
    case actuatorCloseFailed(Int32)

    case aggregate([Self])
}
