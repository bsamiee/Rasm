public import AccessibilityControl
package import AppKit
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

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

    public var outcome: Outcome {
        switch achieved {
        case requested: achieved == previous ? .unchanged : .applied
        default: .constrained
        }
    }
}

public struct WindowFrameCapabilities: Equatable, Sendable {
    public let canMove: Bool
    public let canResize: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    @discardableResult func currentWindow(matching previous: WindowRecord, or failure: WindowServerError = .absent) throws(WindowServerError) -> WindowRecord {
        try WindowServerError.require(window(id: previous.id, reading: []).flatMap { previous.sameOwner(as: $0) ? $0 : nil }, or: failure)
    }

    // --- [CAPABILITIES]

    public func frameCapabilities(of window: WindowRecord) async throws(WindowServerError) -> WindowFrameCapabilities {
        let target = try currentWindow(matching: window)
        let access = try windowAccess.incumbent(for: target.ownerPID)
        return try await access.perform(pid: target.ownerPID) { () throws(WindowServerError) in
            try WindowFrameCapabilities(canMove: access.isSettable(.position, target.id, target.ownerPID), canResize: access.isSettable(.size, target.id, target.ownerPID))
        }
    }

    // --- [BATCH_WRITES]

    public func setFrames(
        _ requests: [FrameWriteRequest], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(),
        onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        let ordered = OrderedDictionary(requests.lazy.map { ($0.windowID, $0) }) { _, last in last }
        return await submit(ordered.keys, motion: motion, policy: policy, displays: displays, clock: clock, onSettled: onSettled) { ordered[$0.id] }
    }

    @discardableResult public func setFrames(
        _ frames: [CGWindowID: CGRect], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(),
        onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        await submit(frames.keys.sorted(), motion: motion, policy: policy, displays: displays, clock: clock, onSettled: onSettled) { window in
            frames[window.id].map { FrameWriteRequest(window, to: $0) }
        }
    }

    package func submit(
        _ requested: some Sequence<CGWindowID>, motion: FrameMotion, policy: FrameWritePolicy, displays: [Display]?, clock: some Clock<Duration>, onSettled: (FrameWriteReport) async -> Void,
        request: (WindowRecord) throws(WindowServerError) -> FrameWriteRequest?
    ) async -> FrameWriteReport {
        let ids = OrderedSet(requested)
        let listed = Result { () throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> in
            try WindowServerError.checkCancellation()
            return try ids.isEmpty ? [] : windows(.ids(ids.elements), reading: [])
        }
        let batch = ids.map { id in
            let result = Result { () throws(WindowServerError) -> (request: FrameWriteRequest, start: CGRect) in
                let current = try WindowServerError.require(listed.get()[id: id], or: .absent)
                let change = try WindowServerError.require(request(current), or: .absent)
                try WindowServerError.require(change.windowID == id && current.isOwned(by: change.pid, connection: change.ownerConnection), .absent)
                return (try change.validated(), current.bounds)
            }
            return (id: id, result: result)
        }
        let accepted = batch.lazy.compactMap(\.result.success)
        let starts = Dictionary(uniqueKeysWithValues: accepted.map { ($0.request.windowID, $0.start) })
        let failures = batch.lazy.compactMap { id, result in result.failure.map { (id, FrameWriteOutcome.failure($0)) } }
        return await frameWriter.write(
            accepted.map(\.request), from: starts, motion: motion, policy: policy, displays: displays, clock: clock, refused: FrameWriteReport(outcomes: Dictionary(uniqueKeysWithValues: failures)),
            onSettled: onSettled)
    }

    // --- [SINGLE_WRITES]

    public func setFrame(
        _ requested: CGRect, for window: WindowRecord, motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> (change: WindowFrameChange, restorationFailure: WindowServerError?) {
        try WindowServerError.checkCancellation()
        let target = try currentWindow(matching: window)
        let request = try FrameWriteRequest(target, to: requested).validated()
        let (outcome, restoration) = await write(request, from: target.bounds, motion: motion, policy: policy, clock: clock)
        let achieved: CGRect =
            switch outcome {
            case .applied(let frame), .failure(.readBack(.rect(let frame)?)): frame
            case .failure(let error): throw error.adding([restoration])
            case .superseded: throw WindowServerError.cancelled.adding([restoration])
            }
        return (WindowFrameChange(windowID: target.id, previous: target.bounds, requested: requested, achieved: achieved), restoration)
    }

    public func setFrame(
        _ requested: CGRect, for element: Element, motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil, accepting placement: WindowPlacement? = nil,
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> (change: WindowFrameChange, restorationFailure: WindowServerError?) {
        let id = try await WindowServerError.require(window(for: element, reading: []), or: .absent).id
        let role = try await WindowServerError.catching { try await element.role() }
        let written = await setFrame(requested, for: element, windowID: id, role: role, in: displays, accepting: placement, motion: motion, policy: policy, clock: clock)
        let achieved = try written.result.mapError { error in error.adding([written.restorationFailure]) }.get()
        return (WindowFrameChange(windowID: id, previous: written.before ?? achieved, requested: requested, achieved: achieved), written.restorationFailure)
    }

    package func setFrame(
        _ requested: CGRect, for element: Element, windowID id: CGWindowID, through expected: ProcessRequests? = nil, role: NSAccessibility.Role?, in displays: [Display]? = nil,
        accepting placement: WindowPlacement? = nil, motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), clock: some Clock<Duration> = ContinuousClock()
    ) async -> (before: CGRect?, result: Result<CGRect, WindowServerError>, restorationFailure: WindowServerError?, observedFrame: CGRect?) {
        do throws(WindowServerError) {
            let worker = try WindowServerError.catching {
                _ = try element.handle(in: accessibility)
                return try accessibility.worker(for: element.process)
            }
            try WindowServerError.require(expected == nil || expected === worker, .noSuchProcess)
            let (pid, isWindow) = (worker.pid, role == .window)
            let request = try FrameWriteRequest(windowID: id, pid: pid, targetFrame: requested, placement: placement).validated()
            var access = WindowAccess.targeted(element, windowID: id, through: worker, role: role)
            let (before, target, canResize) = try await access.perform(pid: pid) { [access] () throws(WindowServerError) in
                let before = try WindowServerError.require(access.frame(id, pid), or: .unanswered)
                let canResize: Bool? = try isWindow && before.size != requested.size ? access.isSettable(.size, id, pid) : nil
                let target = try WindowServerError.require(canResize == false ? placement?.frame(accepting: before.size) : requested, or: .refused)
                let canMove = try isWindow && target.origin != before.origin ? access.isSettable(.position, id, pid) : true
                try WindowServerError.require(canMove, .refused)
                return (before, target, canResize)
            }
            access.canResize = canResize
            let (outcome, restoration) = await write(request.aimed(at: target), from: before, motion: motion, policy: policy, through: access, displays: displays, clock: clock)
            return (before, outcome.result, restoration, outcome.observedFrame)
        } catch { return (nil, .failure(error), nil, nil) }
    }

    private func write(
        _ request: FrameWriteRequest, from before: CGRect, motion: FrameMotion, policy: FrameWritePolicy, through access: WindowAccess? = nil, displays: [Display]? = nil, clock: some Clock<Duration>
    ) async -> (FrameWriteOutcome, WindowServerError?) {
        switch request.targetFrame {
        case before: return (.applied(before), nil)
        default:
            let report = await frameWriter.write([request], from: [request.windowID: before], motion: motion, policy: policy, through: access, displays: displays, clock: clock)
            return (report.outcomes[request.windowID] ?? .superseded, report.restorationFailures[request.pid])
        }
    }
}
