public import CasePaths
public import Concurrency
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum TrackpadError: AggregateError, CancellableError, Hashable {
    case cancelled
    case unavailable
    case listingFailed
    case deviceNotFound(UInt64)

    case alreadyStreaming
    case closePending
    case registrationFailed
    case startFailed(Int32)

    case invalidWaveform
    case waveformCreationFailed
    case unsupportedActuator
    case actuatorOpenFailed(Int32)
    case actuationFailed(Int32)
    case actuatorCloseFailed(Int32)
    case systemActuationsWriteFailed(enabled: Bool, status: Int32)
    case systemActuationsUnconfirmed(enabled: Bool)
    case systemActuationsUnreadable(UInt64)
    case systemForceResponseFailed(Int32)
    case systemForceResponseUnconfirmed(isEnabled: Bool)

    case missingPreferenceDomain
    case staleSnapshot
    case unsupportedSetting(TrackpadSettings.Key)
    case incompatibleTapping
    case conflict(TrackpadSettings.Address)
    case forced(TrackpadSettings.Key)
    case unrestorable(TrackpadSettings.Address)
    case refused(TrackpadSettings.Address)
    case unconfirmed(TrackpadSettings.Address)
    case synchronizationFailed(TrackpadSettings.Store)
    case hidSystemOpenFailed(Int32)
    case hidSystemWriteFailed(Int32)
    case hidSystemCloseFailed(Int32)
    case hidSystemReleaseFailed(Int32)

    case aggregate([Self])
}
