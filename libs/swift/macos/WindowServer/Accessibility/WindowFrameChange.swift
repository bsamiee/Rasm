internal import AppKit
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowFrameCapabilities: Equatable, Sendable {
    public let canMove: Bool
    public let canResize: Bool
}

@MemberwiseInit(.public) public struct WindowFrameChange: Codable, Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case unchanged
        case applied
        case constrained
    }

    public let windowID: CGWindowID
    public let previous: CGRect
    public let requested: CGRect
    public let achieved: CGRect

    public var outcome: Outcome { achieved != requested ? .constrained : achieved == previous ? .unchanged : .applied }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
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

    public func setFrames(
        _ requests: [FrameWriteRequest], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(),
        onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        let listed = requests.isEmpty ? [] : (try? windows(requests.map(\.windowID), reading: [])) ?? []
        let frames = Dictionary(listed.map { window in (window.id, window.bounds) }) { first, _ in first }
        return await frameWriter.write(requests, from: frames, motion: motion, policy: policy, displays: displays, clock: clock, onSettled: onSettled)
    }

    @discardableResult public func setFrames(
        _ frames: [CGWindowID: CGRect], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil
    ) async -> FrameWriteReport {
        do throws(WindowServerError) {
            let records = try frames.isEmpty ? [] : windows(frames.keys.sorted(), reading: [])
            let report = await setFrames(records.compactMap { window in frames[window.id].map { frame in FrameWriteRequest(window, to: frame) } }, motion: motion, policy: policy, in: displays)
            let absent = frames.keys.filter { id in records[id: id] == nil }.map { id in (id, FrameWriteOutcome.failure(.absent)) }
            return FrameWriteReport(outcomes: report.outcomes.merging(absent) { written, _ in written }, restorationFailures: report.restorationFailures)
        } catch { return FrameWriteReport(outcomes: frames.mapValues { _ in .failure(error) }) }
    }

    public func setFrame(
        _ requested: CGRect, for window: WindowRecord, motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> (change: WindowFrameChange, restorationFailure: WindowServerError?) {
        try WindowServerError.checkCancellation()
        let target = try currentWindow(matching: window)
        switch requested {
        case _ where !requested.isFiniteNonEmpty || !requested.size.isPositiveFinite: throw .invalidValue(.rect(requested))
        case target.bounds: return (WindowFrameChange(windowID: target.id, previous: target.bounds, requested: requested, achieved: target.bounds), nil)
        default:
            let report = await setFrames([FrameWriteRequest(target, to: requested)], motion: motion, policy: policy, clock: clock)
            let restorationFailure = report.restorationFailures[target.ownerPID]
            let achieved: CGRect =
                switch report.outcomes[target.id] {
                case .applied(let frame): frame
                case .failure(let error):
                    switch (error, restorationFailure) {
                    case (.readBack(.some(.rect(let frame))), _): frame
                    case (_, let restore?): throw error.adding([restore])
                    case (_, nil): throw error
                    }
                case .superseded, nil: throw .cancelled
                }
            return (WindowFrameChange(windowID: target.id, previous: target.bounds, requested: requested, achieved: achieved), restorationFailure)
        }
    }

    func currentWindow(matching previous: WindowRecord) throws(WindowServerError) -> WindowRecord {
        switch try window(id: previous.id, reading: []) {
        case let window? where window.ownerPID == previous.ownerPID && (previous.ownerConnection == 0 || window.ownerConnection == previous.ownerConnection): window
        case .some, nil: throw .absent
        }
    }
}
