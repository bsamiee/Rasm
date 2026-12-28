public import AccessibilityControl
package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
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
        switch target.ownerPID {
        case getpid() where await MainActor.run(body: { NSApp?.window(withWindowNumber: Int(target.id)) != nil }): return WindowFrameCapabilities(canMove: true, canResize: true)
        default:
            let access = try windowAccess.incumbent(for: target.ownerPID)
            return try await access.perform(pid: target.ownerPID) { () throws(WindowServerError) in
                try WindowFrameCapabilities(canMove: access.isSettable(.position, target.id, target.ownerPID), canResize: access.isSettable(.size, target.id, target.ownerPID))
            }
        }
    }

    // --- [BATCH_WRITES]

    public func setFrames(
        _ requests: [FrameWriteRequest], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(),
        onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        let ordered = OrderedDictionary(requests.map { ($0.windowID, $0) }) { _, last in last }
        return await submit(Array(ordered.keys), motion: motion, policy: policy, displays: displays, clock: clock, onSettled: onSettled) { ordered[$0.id] }
    }

    @discardableResult public func setFrames(
        _ frames: [CGWindowID: CGRect], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil
    ) async -> FrameWriteReport {
        await submit(frames.keys.sorted(), motion: motion, policy: policy, displays: displays, clock: ContinuousClock(), onSettled: { _ in }) { window in
            frames[window.id].map { FrameWriteRequest(window, to: $0) }
        }
    }

    private func submit(
        _ ids: [CGWindowID], motion: FrameMotion, policy: FrameWritePolicy, displays: [Display]?, clock: some Clock<Duration>, onSettled: (FrameWriteReport) async -> Void,
        request: (WindowRecord) -> FrameWriteRequest?
    ) async -> FrameWriteReport {
        let listed = Result { () throws(WindowServerError) -> IdentifiedArrayOf<WindowRecord> in
            try WindowServerError.checkCancellation()
            return try windows(.ids(ids), reading: [])
        }
        let decisions = ids.map { id in
            (
                id,
                Result { () throws(WindowServerError) -> FrameWriteRequest in
                    switch try listed.get()[id: id] {
                    case let current?:
                        switch request(current) {
                        case let change? where current.isOwned(by: change.pid, connection: change.ownerConnection): return try change.validated()
                        default: throw .absent
                        }
                    case nil: throw .absent
                    }
                }
            )
        }
        let errors = decisions.compactMap { id, result -> (CGWindowID, FrameWriteOutcome)? in
            switch result {
            case .failure(let error): (id, .failure(error))
            case .success: nil
            }
        }
        let refused = FrameWriteReport(outcomes: Dictionary(uniqueKeysWithValues: errors))
        let accepted = decisions.compactMap { _, result -> FrameWriteRequest? in
            switch result {
            case .success(let request): request
            case .failure: nil
            }
        }
        let frames: [CGWindowID: CGRect] =
            switch listed {
            case .success(let windows): Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0.bounds) })
            case .failure: [:]
            }
        return await frameWriter.write(accepted, from: frames, motion: motion, policy: policy, displays: displays, clock: clock, refused: refused, onSettled: onSettled)
    }

    public func setFrame(
        _ requested: CGRect, for window: WindowRecord, motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> (change: WindowFrameChange, restorationFailure: WindowServerError?) {
        try WindowServerError.checkCancellation()
        let target = try currentWindow(matching: window)
        let request = try FrameWriteRequest(target, to: requested).validated()
        switch requested {
        case target.bounds: return (WindowFrameChange(windowID: target.id, previous: target.bounds, requested: requested, achieved: target.bounds), nil)
        default:
            let report = await frameWriter.write([request], from: [target.id: target.bounds], motion: motion, policy: policy, clock: clock)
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

    public func setFrame(
        _ requested: CGRect, for element: Element, motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), in displays: [Display]? = nil, accepting placement: WindowPlacement? = nil,
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> (change: WindowFrameChange, restorationFailure: WindowServerError?) {
        let worker = try WindowServerError.catching { try element.client.worker(for: element.receiver()) }
        switch try await window(for: element, reading: []) {
        case let window?:
            let id = window.id
            let role = try await WindowServerError.catching { try await element.role() }
            let access = WindowAccess.targeted(element, windowID: id, through: worker, role: role)
            let areas =
                switch displays {
                case let supplied?: supplied
                case nil: await Display.screens()
                }
            let written = await writeFrame(requested, for: id, pid: worker.pid, through: access, role: role, in: areas, accepting: placement, motion: motion, policy: policy, clock: clock)
            switch (written.result, written.before, written.restorationFailure) {
            case (.success(let achieved), let before?, let failure): return (WindowFrameChange(windowID: id, previous: before, requested: requested, achieved: achieved), failure)
            case (.success, nil, let failure): throw WindowServerError.unanswered.adding(failure.map { [$0] } ?? [])
            case (.failure(let failure), _, let restoration): throw failure.adding(restoration.map { [$0] } ?? [])
            }
        case nil: throw .absent
        }
    }

    package func setFrame(
        _ requested: CGRect, for element: AXUIElement, windowID: CGWindowID, through worker: ProcessRequests, role: NSAccessibility.Role?, in displays: [Display],
        accepting placement: WindowPlacement? = nil, motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), clock: some Clock<Duration> = ContinuousClock()
    ) async -> (result: Result<CGRect, WindowServerError>, restorationFailure: WindowServerError?) {
        do throws(WindowServerError) {
            let target = try WindowServerError.catching { try accessibility.element(element) }
            switch target.process {
            case worker.identity where worker.identity != nil:
                let access = WindowAccess.targeted(target, windowID: windowID, through: worker, role: role)
                let written = await writeFrame(requested, for: windowID, pid: worker.pid, through: access, role: role, in: displays, accepting: placement, motion: motion, policy: policy, clock: clock)
                return (written.result, written.restorationFailure)
            default: throw .noSuchProcess
            }
        } catch { return (.failure(error), nil) }
    }

    private func writeFrame(
        _ requested: CGRect, for id: CGWindowID, pid: pid_t, through access: WindowAccess, role: NSAccessibility.Role?, in displays: [Display], accepting placement: WindowPlacement?,
        motion: FrameMotion, policy: FrameWritePolicy, clock: some Clock<Duration>
    ) async -> (before: CGRect?, result: Result<CGRect, WindowServerError>, restorationFailure: WindowServerError?) {
        let prepared = await Result { () async throws(WindowServerError) in
            _ = try FrameWriteRequest(windowID: id, pid: pid, targetFrame: requested).validated()
            return try await access.perform(pid: pid) { () throws(WindowServerError) -> (before: CGRect, target: CGRect) in
                let before =
                    switch try access.frame(id, pid) {
                    case let frame?: frame
                    case nil: throw WindowServerError.unanswered
                    }
                let sizeCanChange = role != .window || before.size == requested.size
                let target: CGRect? =
                    switch (sizeCanChange, placement) {
                    case (true, _): requested
                    case (false, _) where try access.isSettable(.size, id, pid): requested
                    case (false, let placement?): placement.frame(accepting: before.size)
                    case (false, nil): nil
                    }
                return switch target {
                case let frame? where role != .window || frame.origin == before.origin: (before, frame)
                case let frame? where try access.isSettable(.position, id, pid): (before, frame)
                default: throw .refused
                }
            }
        }
        switch prepared {
        case .failure(let failure): return (nil, .failure(failure), nil)
        case .success((let before, let target)) where before == target: return (before, .success(target), nil)
        case .success((let before, let target)):
            let request = FrameWriteRequest(windowID: id, pid: pid, targetFrame: target, placement: placement)
            let report = await frameWriter.write([request], from: [id: before], motion: motion, policy: policy, through: access, displays: displays, clock: clock)
            let result: Result<CGRect, WindowServerError> =
                switch report.outcomes[id] {
                case .applied(let frame)?: .success(frame)
                case .failure(let failure)?: .failure(failure)
                case .superseded?, nil: .failure(.cancelled)
                }
            return (before, result, report.restorationFailures[pid])
        }
    }

    func currentWindow(matching previous: WindowRecord) throws(WindowServerError) -> WindowRecord {
        switch try window(id: previous.id, reading: []) {
        case let window? where previous.sameOwner(as: window): window
        case .some, nil: throw .absent
        }
    }
}

extension FrameWriteRequest {
    fileprivate func validated() throws(WindowServerError) -> Self {
        switch targetFrame.isFiniteNonEmpty && targetFrame.size.isPositiveFinite {
        case true: self
        case false: throw .invalidValue(.rect(targetFrame))
        }
    }
}
