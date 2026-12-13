internal import AppKit
public import CoreGraphics
internal import Desktop
internal import Encoding

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowFrameCapabilities: Equatable, Sendable {
    public let canMove: Bool
    public let canResize: Bool
}

public struct WindowFrameChange: Codable, Equatable, Sendable {
    // --- [TYPES]

    public enum Outcome: Equatable, Sendable {
        case unchanged
        case applied
        case constrained
    }

    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let previous: CGRect
    public let requested: CGRect
    public let achieved: CGRect

    public var outcome: Outcome { achieved != requested ? .constrained : achieved == previous ? .unchanged : .applied }

    public init(windowID: CGWindowID, previous: CGRect, requested: CGRect, achieved: CGRect) {
        (self.windowID, self.previous, self.requested, self.achieved) = (windowID, previous, requested, achieved)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    /// Reads movement and resize capability for the current window owner.
    public func frameCapabilities(of window: WindowRecord) async throws(WindowServerError) -> WindowFrameCapabilities {
        let target = try currentWindow(matching: window)
        switch target.ownerPID {
        case getpid() where await MainActor.run(body: { NSApp?.window(withWindowNumber: Int(target.id)) != nil }): return WindowFrameCapabilities(canMove: true, canResize: true)
        default:
            return try await windowAccess.perform(pid: target.ownerPID) { [windowAccess] () throws(WindowServerError) in
                try WindowFrameCapabilities(canMove: windowAccess.isSettable(.position, target.id, target.ownerPID), canResize: windowAccess.isSettable(.size, target.id, target.ownerPID))
            }
        }
    }

    /// Returns the native read-back geometry in Quartz coordinates and any accessibility-state restoration failure.
    public func setFrame(_ requested: CGRect, for window: WindowRecord) async throws(WindowServerError) -> (change: WindowFrameChange, restorationFailure: WindowServerError?) {
        let subject = "frame of window \(window.id)"
        try WindowServerError.catching(subject: subject) { try Task.checkCancellation() }
        let target = try currentWindow(matching: window)
        switch requested {
        case _ where !requested.isFiniteNonEmpty || !requested.size.isPositiveFinite: throw .init(subject: subject, reason: .invalidValue(.rect(requested)))
        case target.bounds: return (WindowFrameChange(windowID: target.id, previous: target.bounds, requested: requested, achieved: target.bounds), nil)
        default:
            let (outcome, restorationFailure) = await frameWriter.apply(requested, to: target.id, pid: target.ownerPID)
            let achieved: CGRect =
                switch outcome {
                case .applied(let frame): frame
                case .failure(let error):
                    switch (error.reason, restorationFailure) {
                    case (.readBack(.some(.rect(let frame))), _): frame
                    case (_, let restore?): throw .init(subject: subject, reason: .attempts([error, restore]))
                    case (_, nil): throw error
                    }
                case .skippedStale: throw .init(subject: subject, reason: .cancelled)
                }
            return (WindowFrameChange(windowID: target.id, previous: target.bounds, requested: requested, achieved: achieved), restorationFailure)
        }
    }

    private func currentWindow(matching previous: WindowRecord) throws(WindowServerError) -> WindowRecord {
        let subject = "identity of window \(previous.id)"
        let observed = observedWindows([previous.id], reading: [])
        let current = observed?.first { window in window.id == previous.id }
        return switch (observed, current) {
        case let (_, window?) where window.ownerPID == previous.ownerPID && (previous.ownerConnection == 0 || window.ownerConnection == previous.ownerConnection): window
        case (nil, _): throw WindowServerError(subject: subject, reason: .unanswered)
        case (.some, _): throw WindowServerError(subject: subject, reason: .absent)
        }
    }
}
