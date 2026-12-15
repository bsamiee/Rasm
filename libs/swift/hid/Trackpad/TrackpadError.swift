public import CasePaths
public import Encoding

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct TrackpadError: DomainError, Equatable {
    @CasePathable @ErrorReason public enum Reason: Equatable {
        case unavailable
        case deviceNotFound(UInt64)
        case alreadyStreaming
        case closePending
        case registrationFailed
        case startFailed(Int32)
    }
}
