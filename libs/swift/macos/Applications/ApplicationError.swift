public import CasePaths
public import Concurrency
internal import Dispatch
public import Encoding
public import Files
public import Foundation
internal import Privacy
public import Processes
public import Search
public import System

// --- [VALUES] --------------------------------------------------------------------------

let blockingCalls = DispatchConcurrentQueue(label: #fileID)

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError @dynamicMemberLookup public enum ApplicationError: AggregateError, CancellableError, ClassifyingError, Equatable {
    case absent
    case alreadyRunning
    case multipleInstancesProhibited(running: ProcessInstance)
    case launchTimedOut
    case terminationTimedOut
    case notRunning
    case refused
    case unsupportedOpenParameters
    case noExecutable
    case cancelled
    case undeclared
    case invalidDefinition
    case encodingFailed
    case activating
    case deadlineExpired
    case invalidReply
    case invalidData
    case osa(AppleEventStatus)
    case notPermitted(AppleEventStatus)
    case undelivered(AppleEventStatus)
    case unanswered(AppleEventStatus)
    case replied(AppleEventStatus, message: String?, offending: String?)
    case security(SecurityError)
    case process(ProcessError)
    case unmatched(SearchError)
    case file(FileError)
    case system(Errno)
    case foundation(NSError)
    case aggregate([Self])

    public init(classifying error: any Error) { self.init(error) { _, cause in .foundation(cause) } }

    init(_ error: any Error, status classify: (OSStatus, NSError) -> Self) {
        self =
            switch error {
            case let value as Self: value
            case _ where error.isCancellation: .cancelled
            case let value as Errno: .system(value)
            case let value as SearchError: .unmatched(value)
            case let value as FileError: .file(value)
            case let value as ProcessError: .process(value)
            case let value as SecurityError: .security(value)
            case let status as SecurityStatus: .security(SecurityError(status))
            case let status as AppleEventStatus: .init(appleEvent: status)
            default: (error as NSError).classified(system: Self.system, status: classify, other: Self.foundation)
            }
    }

    public var recoverySuggestion: String? { self[case: \.notPermitted]?.automationRefusal.flatMap(Permission.appleEvents.missing(when:))?.recoverySuggestion ?? underlyingRecoverySuggestion }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.reason == rhs.reason }

    static func checkDeadline<C: Clock>(_ deadline: C.Instant?, clock: C = ContinuousClock(), or failure: @autoclosure () -> Self = .deadlineExpired) throws(Self) {
        try checkCancellation()
        try require(deadline.map { clock.now < $0 } != false, failure())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@concurrent func blocking<Value: Sendable, Failure: CancellableError>(_ call: @Sendable () throws(Failure) -> Value) async throws(Failure) -> Value {
    try Failure.checkCancellation()
    return try await withTaskExecutorPreference(blockingCalls) { () throws(Failure) in
        try Failure.checkCancellation()
        return try call()
    }
}

@concurrent func blocking<Value: Sendable>(by deadline: ContinuousClock.Instant?, _ call: @Sendable () throws(ApplicationError) -> Value) async throws(ApplicationError) -> Value {
    try ApplicationError.checkDeadline(deadline)
    return try await blocking { () throws(ApplicationError) in
        try ApplicationError.checkDeadline(deadline)
        return try call()
    }
}
