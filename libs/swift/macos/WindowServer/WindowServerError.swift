public import AccessibilityControl
internal import Algorithms
internal import ApplicationServices.HIServices
public import CasePaths
public import Concurrency
public import CoreGraphics
public import Desktop
public import Encoding
public import Foundation
public import Privacy
public import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum WindowServerError: AggregateError, CancellableError, ClassifyingError, Equatable {
    case privacy(PrivacyError)
    case accessibility(AccessibilityStatus)
    case accessibilityResponse(AccessibilityError)
    case windowServer(GraphicsStatus)
    case system(Errno)
    case foundation(NSError)
    case rendering(RenderingError)
    case absent
    case invalidValue(AttributeScalar)
    case unanswered
    case unansweredMayHaveRun
    case notOpen
    case refused
    case readBack(AttributeScalar?)
    case recoveryPending([Self])
    case aggregate([Self])
    case noSuchProcess
    case unresponsive(stall: Duration)
    case circuitOpen(retryAfter: Duration)
    case noBackingStore
    case cancelled

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let value as AccessibilityError: Self(value)
            case let value as PrivacyError: .privacy(value)
            case let value as AccessibilityStatus: .accessibility(value)
            case let value as GraphicsStatus: .windowServer(value)
            case let value as Errno: .system(value)
            case let value as RenderingError: .rendering(value)
            default: .foundation(error as NSError)
            }
    }
}

extension WindowServerError {
    public init(_ code: CGError) { self = .windowServer(GraphicsStatus(code)) }

    public init(_ error: AccessibilityError) {
        self =
            switch error {
            case .missing, .null, .malformed, .incomplete, .unsupported: .accessibilityResponse(error)
            case .privacy(let cause): .privacy(cause)
            case .accessibility(let status): .accessibility(status)
            case .system(let code): .system(code)
            case .foundation(let cause): .foundation(cause)
            case .absent: .absent
            case .invalidValue(let value): .invalidValue(value)
            case .unanswered: .unanswered
            case .unansweredMayHaveRun: .unansweredMayHaveRun
            case .notOpen: .notOpen
            case .noSuchProcess: .noSuchProcess
            case .unresponsive(let stall): .unresponsive(stall: stall)
            case .circuitOpen(let delay): .circuitOpen(retryAfter: delay)
            case .cancelled: .cancelled
            }
    }

    init(inquiry error: Errno) { self = error == .noSuchProcess ? .noSuchProcess : .system(error) }

    private struct Traits: OptionSet {
        static let absent = Self(rawValue: 1 << 0)
        static let unanswered = Self(rawValue: 1 << 1)
        static let mayHaveMoved = Self(rawValue: 1 << 2)
        static let needsReadBack = Self(rawValue: 1 << 3)
        static let lacksBackingStore = Self(rawValue: 1 << 4)

        let rawValue: Int
    }

    private var traits: Traits {
        switch self {
        case .absent: .absent
        case .accessibility(let status): status.code.isAbsent ? .absent : []
        case .accessibilityResponse(let error): error.isAbsent ? .absent : []
        case .unanswered: [.unanswered, .mayHaveMoved]
        case .unansweredMayHaveRun: [.unanswered, .mayHaveMoved, .needsReadBack]
        case .unresponsive, .circuitOpen: .unanswered
        case .readBack: .mayHaveMoved
        case .recoveryPending: [.mayHaveMoved, .needsReadBack]
        case .noBackingStore: .lacksBackingStore
        case .foundation(let error): (error as? SCStreamError).map { error in Self.transientCaptureFailures.contains(error.code) } == true ? .lacksBackingStore : []
        case .privacy, .windowServer, .system, .rendering, .invalidValue, .notOpen, .refused, .aggregate, .noSuchProcess, .cancelled: []
        }
    }

    private static let transientCaptureFailures: Set<SCStreamError.Code> = [.failedToStart, .failedApplicationConnectionInterrupted, .internalError, .noWindowList, .noCaptureSource, .notSupported]

    package var isUnanswered: Bool { traits.contains(.unanswered) }
    package var isAbsent: Bool { traits.contains(.absent) }
    package var canRetryBackingStore: Bool { !errors.isEmpty && errors.allSatisfy { error in error.traits.contains(.lacksBackingStore) } }
    var isAmbiguous: Bool { traits.contains(.mayHaveMoved) }
    var needsReadBack: Bool { errors.contains { error in error.traits.contains(.needsReadBack) } }
    var mayHaveMoved: Bool { errors.contains { error in error.traits.contains(.mayHaveMoved) } }

    var lastFrameEvidence: Self? {
        (self[case: \.aggregate] ?? self[case: \.recoveryPending])?.reversed().firstNonNil(\.lastFrameEvidence) ?? (traits.contains(.needsReadBack) || self.is(\.readBack) ? self : nil)
    }

    var shownFrame: CGRect? {
        let shown: AttributeScalar? = self[case: \.readBack] ?? nil
        return shown?[case: \.rect]
    }

    var afterSubmission: Self { errors.contains(.unansweredMayHaveRun) ? self : Self.unansweredMayHaveRun.adding([self]) }

    package static func check(_ code: CGError) throws(Self) { try require(code == .success, Self(code)) }

    static func checkSubmission(_ code: CGError, awaitingObservation: Bool = false) throws(Self) {
        try require(code != .cannotComplete || awaitingObservation, .unansweredMayHaveRun)
        try check(code == .cannotComplete ? .success : code)
    }
}
