public import AccessibilityControl
package import AppKit
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections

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

    public var outcome: Outcome {
        switch achieved {
        case requested where achieved == previous: .unchanged
        case requested: .applied
        default: .constrained
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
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
        return await submit(Array(ordered.keys), motion: motion, policy: policy, displays: displays, clock: clock, onSettled: onSettled) { ordered[$0.id] }
    }

    @discardableResult public func setFrames(
        _ frames: [CGWindowID: CGRect], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(),
        onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        await submit(frames.keys.sorted(), motion: motion, policy: policy, displays: displays, clock: clock, onSettled: onSettled) { window in
            frames[window.id].map { FrameWriteRequest(window, to: $0) }
        }
    }

    private func submit(
        _ ids: [CGWindowID], motion: FrameMotion, policy: FrameWritePolicy, displays: [Display]?, clock: some Clock<Duration>, onSettled: (FrameWriteReport) async -> Void,
        request: (WindowRecord) -> FrameWriteRequest?
    ) async -> FrameWriteReport {
        let listed = Result { () throws(WindowServerError) in
            try WindowServerError.checkCancellation()
            return try windows(.ids(ids), reading: [])
        }
        let decisions = ids.map { id in
            let accepted = Result { () throws(WindowServerError) -> FrameWriteRequest in
                let current = try WindowServerError.require(listed.get()[id: id], or: .absent)
                let change = try WindowServerError.require(request(current), or: .absent)
                try WindowServerError.require(current.isOwned(by: change.pid, connection: change.ownerConnection), .absent)
                return try change.validated()
            }
            return (id: id, request: accepted)
        }
        let refused = decisions.compactMap { id, request in request[case: \.failure].map { (id, FrameWriteOutcome.failure($0)) } }
        let frames = Dictionary(uniqueKeysWithValues: (listed[case: \.success] ?? []).map { ($0.id, $0.bounds) })
        return await frameWriter.write(
            decisions.compactMap { $0.request[case: \.success] }, from: frames, motion: motion, policy: policy, displays: displays, clock: clock,
            refused: FrameWriteReport(outcomes: Dictionary(uniqueKeysWithValues: refused)), onSettled: onSettled)
    }

    // --- [SINGLE_WRITES]

    public func setFrame(
        _ requested: CGRect, for window: WindowRecord, motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> (change: WindowFrameChange, restorationFailure: WindowServerError?) {
        try WindowServerError.checkCancellation()
        let target = try currentWindow(matching: window)
        let request = try FrameWriteRequest(target, to: requested).validated()
        let written: (result: Result<CGRect, WindowServerError>, restorationFailure: WindowServerError?) =
            await requested == target.bounds ? (.success(requested), nil) : write(request, from: target.bounds, motion: motion, policy: policy, clock: clock)
        let achieved: CGRect =
            switch written.result {
            case .success(let frame), .failure(.readBack(.rect(let frame)?)): frame
            case .failure(let error): throw error.adding([written.restorationFailure])
            }
        return (WindowFrameChange(windowID: target.id, previous: target.bounds, requested: requested, achieved: achieved), written.restorationFailure)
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
    ) async -> (before: CGRect?, result: Result<CGRect, WindowServerError>, restorationFailure: WindowServerError?) {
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
            let written: (result: Result<CGRect, WindowServerError>, restorationFailure: WindowServerError?) =
                await before == target
                ? (.success(target), nil) : write(request.aimed(at: target), from: before, motion: motion, policy: policy, through: access, displays: displays, clock: clock)
            return (before, written.result, written.restorationFailure)
        } catch { return (nil, .failure(error), nil) }
    }

    private func write(
        _ request: FrameWriteRequest, from before: CGRect, motion: FrameMotion, policy: FrameWritePolicy, through access: WindowAccess? = nil, displays: [Display]? = nil,
        clock: some Clock<Duration>
    ) async -> (result: Result<CGRect, WindowServerError>, restorationFailure: WindowServerError?) {
        let report = await frameWriter.write([request], from: [request.windowID: before], motion: motion, policy: policy, through: access, displays: displays, clock: clock)
        let result: Result<CGRect, WindowServerError> =
            switch report.outcomes[request.windowID] {
            case .applied(let frame)?: .success(frame)
            case .failure(let failure)?: .failure(failure)
            case .superseded?, nil: .failure(.cancelled)
            }
        return (result, report.restorationFailures[request.pid])
    }

    @discardableResult func currentWindow(matching previous: WindowRecord) throws(WindowServerError) -> WindowRecord {
        let window = try WindowServerError.require(window(id: previous.id, reading: []), or: .absent)
        try WindowServerError.require(previous.sameOwner(as: window), .absent)
        return window
    }
}

extension FrameWriteRequest {
    fileprivate func validated() throws(WindowServerError) -> Self {
        try WindowServerError.require(targetFrame.isFiniteNonEmpty && targetFrame.size.isPositiveFinite, .invalidValue(.rect(targetFrame)))
        return self
    }
}
