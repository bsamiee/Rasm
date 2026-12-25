internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import CasePaths
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameWriteMode: Sendable {
    case automatic
    case positionThenSize
    case sizeThenPosition
    case tripleSet

    func attributes(from current: CGRect?, to target: CGRect, in displays: [Display], tolerance: CGFloat) -> [NSAccessibility.Attribute] {
        let excess = { (rect: CGRect, bounds: CGRect) -> CGFloat in
            max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX) + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
        }
        let balance: CGFloat? = current.flatMap { (current: CGRect) -> CGFloat? in
            Display.greatestOverlap(for: current, in: displays).flatMap { (area: Display) -> CGFloat? in
                area.bounds.contains(target) && area.usableBounds.insetBy(dx: -tolerance, dy: -tolerance).contains(current)
                    ? excess(CGRect(origin: target.origin, size: current.size), area.usableBounds) - excess(CGRect(origin: current.origin, size: target.size), area.usableBounds) : nil
            }
        }
        return switch (self, current, balance) {
        case (.positionThenSize, _, _): [.position, .size]
        case (.sizeThenPosition, _, _): [.size, .position]
        case (.automatic, let current?, _) where current.origin == target.origin || current.size == target.size:
            (current.origin == target.origin ? [] : [.position]) + (current.size == target.size ? [] : [.size])
        case (.automatic, _, let balance?) where balance < -tolerance: [.position, .size]
        case (.automatic, _, let balance?) where balance > tolerance: [.size, .position]
        case (.automatic, _, _), (.tripleSet, _, _): [.size, .position, .size]
        }
    }
}

public enum WriteLane: Comparable, Sendable {
    case ordinary
    case park
    case closing
}

@MemberwiseInit(.public) public struct FrameWriteRequest: Hashable, Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let targetFrame: CGRect
    @Init(default: WriteLane.ordinary) public let lane: WriteLane
    @Init(default: nil) public let mode: FrameWriteMode?
    @Init(default: nil) public let placement: WindowPlacement?
}

@CasePathable @dynamicMemberLookup public enum FrameWriteOutcome: Equatable, Sendable {
    case applied(CGRect)
    case superseded
    case failure(WindowServerError)
}

@MemberwiseInit(.public) public struct FrameWriteReport: Sendable {
    @Init(.public) public fileprivate(set) var outcomes: [CGWindowID: FrameWriteOutcome] = [:]
    @Init(.public) public fileprivate(set) var restorationFailures: [pid_t: WindowServerError] = [:]
}

@MemberwiseInit(.public) public struct FrameWritePolicy: Equatable, Sendable {
    public var mode: FrameWriteMode = .automatic
    public var suspendsEnhancedUserInterface: Bool = true
    public var verifiesReadBack: Bool = true
    public var readBackTolerance: CGFloat = 2
}

@MemberwiseInit(.package) package final class FrameWriter: Sendable {
    private static let locks = AsyncLock(keyedBy: pid_t.self)
    private static let unanswered: [WindowServerError.Reason] = [.unanswered, .unansweredMayHaveRun, .accessibility(AccessibilityStatus(.cannotComplete))]
    private static let unsupported: [WindowServerError.Reason] = [.notOpen, .accessibility(AccessibilityStatus(.attributeUnsupported)), .accessibility(AccessibilityStatus(.notImplemented))]

    private let latest = Mutex<[CGWindowID: UUID]>([:])
    @Init(.package) private let accessor: AXWindowAccess
    @Init(.package) private let policy: FrameWritePolicy
    @Init(.package, default: { await MainActor.run { NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled } }, escaping: true) private let isAssistiveTechnologyActive:
        @Sendable () async -> Bool

    @MainActor private static func localWindow(_ id: CGWindowID) -> NSWindow? { NSApp?.window(withWindowNumber: Int(id)) }

    // --- [BATCH]

    package func invalidate(windowID: CGWindowID) { latest.withLock { table in table[windowID] = nil } }

    package func write(
        _ requests: some Sequence<FrameWriteRequest>, from frames: [CGWindowID: CGRect] = [:], motion: FrameMotion = .instant, displays: [Display]? = nil,
        clock: some Clock<Duration> = ContinuousClock()
    ) async -> FrameWriteReport {
        let turn = UUID()
        let ordered = Dictionary(requests.map { request in (request.windowID, request) }) { _, last in last }.values.sorted { lhs, rhs in (rhs.lane, lhs.windowID) < (lhs.lane, rhs.windowID) }
        latest.withLock { table in table.merge(ordered.map { request in (request.windowID, turn) }) { _, turn in turn } }
        defer { latest.withLock { table in table = table.filter { _, held in held != turn } } }
        let own = ordered.filter { request in request.pid == getpid() }
        let local = own.isEmpty ? [] : await MainActor.run { Set(own.map(\.windowID).filter { id in Self.localWindow(id) != nil }) }
        let remote = ordered.filter { request in !local.contains(request.windowID) }
        let areas: [Display] =
            switch displays {
            case let given?: given
            case nil where remote.contains(where: { request in request.mode ?? policy.mode == .automatic }): await Display.screens()
            case nil: []
            }
        let moving = { @Sendable (batch: [FrameWriteRequest]) in batch.filter { request in frames[request.windowID].map { frame in frame != request.targetFrame } ?? false } }
        return await withTaskGroup(of: FrameWriteReport.self) { group in
            group.addTask { [self] in
                let batch = ordered.filter { request in local.contains(request.windowID) }
                await step(moving(batch), from: frames, motion: motion, clock: clock) { requests in await place(requests, turn: turn, verifying: false) }
                return FrameWriteReport(outcomes: await place(batch, turn: turn, verifying: policy.verifiesReadBack))
            }
            Dictionary(grouping: remote, by: \.pid).forEach { pid, batch in
                group.addTask { [self] in
                    let suspends = policy.suspendsEnhancedUserInterface ? !(await isAssistiveTechnologyActive()) : false
                    let written = await Result { () async throws(WindowServerError) -> FrameWriteReport in
                        try await Self.locks.withLock(for: pid, cancelled: WindowServerError(.cancelled)) { () async throws(WindowServerError) -> FrameWriteReport in
                            let animated = moving(batch)
                            let suspended = animated.isEmpty || !suspends ? nil : try await accessor.perform(pid: pid) { [self] () throws(WindowServerError) in try suspend(pid) }
                            await step(animated, from: frames, motion: motion, clock: clock) { requests in
                                switch await Result(catching: { () async throws(WindowServerError) in
                                    try await accessor.perform(pid: pid) { [self] in write(requests, turn: turn, in: areas, verifying: false) }
                                }) {
                                case .success(let outcomes): outcomes
                                case .failure: [:]
                                }
                            }
                            return try await finish(batch, of: pid, suspended: suspended, suspends: suspends, turn: turn, in: areas)
                        }
                    }
                    return switch written {
                    case .success(let report): report
                    case .failure(let error): FrameWriteReport(outcomes: settle(batch, turn: turn) { _ throws(WindowServerError) in throw error })
                    }
                }
            }
            return await group.reduce(into: FrameWriteReport()) { all, settled in
                all.outcomes.merge(settled.outcomes) { _, latest in latest }
                all.restorationFailures.merge(settled.restorationFailures) { _, latest in latest }
            }
        }
    }

    private func step(
        _ moving: [FrameWriteRequest], from frames: [CGWindowID: CGRect], motion: FrameMotion, clock: some Clock<Duration>, _ pass: ([FrameWriteRequest]) async -> [CGWindowID: FrameWriteOutcome]
    ) async {
        var active = moving
        var steps = motion.steps(clock: clock).makeAsyncIterator()
        while !active.isEmpty, let progress = await steps.next(isolation: #isolation) {
            let outcomes = await pass(
                active.map { request in
                    FrameWriteRequest(
                        windowID: request.windowID, pid: request.pid, targetFrame: (frames[request.windowID] ?? request.targetFrame).interpolated(to: request.targetFrame, at: progress),
                        lane: request.lane, mode: request.mode)
                })
            active = active.filter { request in outcomes[request.windowID]?.applied != nil }
        }
    }

    private func finish(_ batch: [FrameWriteRequest], of pid: pid_t, suspended: Bool?, suspends: Bool, turn: UUID, in displays: [Display]) async throws(WindowServerError) -> FrameWriteReport {
        let cancelled = Task.isCancelled
        let settled = { () async throws(WindowServerError) -> FrameWriteReport in
            try await self.accessor.perform(pid: pid) { () throws(WindowServerError) -> FrameWriteReport in
                let suspended = try suspended ?? (suspends && batch.contains { request in self.holds(request, turn: turn) } ? self.suspend(pid) : false)
                let outcomes =
                    cancelled
                    ? self.settle(batch, turn: turn) { _ throws(WindowServerError) in throw WindowServerError(.cancelled) }
                    : self.write(batch, turn: turn, in: displays, verifying: self.policy.verifiesReadBack)
                return FrameWriteReport(outcomes: outcomes, restorationFailures: suspended ? self.resume(pid).map { failure in [pid: failure] } ?? [:] : [:])
            }
        }
        return suspended == true ? try await withTaskCancellationShield(operation: settled) : try await settled()
    }

    // --- [WRITES]

    package func write(
        _ target: CGRect, to windowID: CGWindowID, pid: pid_t, mode: FrameWriteMode? = nil, displays: [Display] = [], placement: WindowPlacement? = nil, verifying: Bool? = nil
    ) throws(WindowServerError) -> CGRect {
        let resolved = mode ?? policy.mode
        let before: CGRect? = resolved == .automatic ? try accessor.frame(windowID, pid) : nil
        let attributes = resolved.attributes(from: before, to: target, in: displays, tolerance: policy.readBackTolerance)
        let write = { (attribute: NSAccessibility.Attribute, frame: CGRect) throws(WindowServerError) -> Bool in
            try WindowServerError.catching { try Task.checkCancellation() }
            return switch Result(catching: { () throws(WindowServerError) in try self.accessor.writeFrameAttribute(attribute, .rect(frame), windowID, pid) }) {
            case .success: false
            case .failure(Self.unanswered): true
            case .failure(let error): throw error
            }
        }
        let uncertain = try attributes.map { attribute throws(WindowServerError) in try write(attribute, target) }.contains(true)
        let observed = try attributes.isEmpty ? before : accessor.frame(windowID, pid)
        return try settle(observed, against: target, placement: placement, verifying: verifying ?? policy.verifiesReadBack || uncertain) { frame throws(WindowServerError) in
            let refused = try write(.position, frame)
            return (try accessor.frame(windowID, pid), refused)
        }
    }

    private func write(_ requests: [FrameWriteRequest], turn: UUID, in displays: [Display], verifying: Bool) -> [CGWindowID: FrameWriteOutcome] {
        settle(requests, turn: turn) { request throws(WindowServerError) in
            try write(request.targetFrame, to: request.windowID, pid: request.pid, mode: request.mode, displays: displays, placement: request.placement, verifying: verifying)
        }
    }

    @MainActor private func place(_ requests: [FrameWriteRequest], turn: UUID, verifying: Bool) -> [CGWindowID: FrameWriteOutcome] {
        let coordinates = CGAffineTransform.quartzToAppKit
        return settle(requests, turn: turn) { request throws(WindowServerError) in
            try WindowServerError.catching { try Task.checkCancellation() }
            switch Self.localWindow(request.windowID) {
            case nil: throw WindowServerError(.absent)
            case let window?:
                window.setFrame(request.targetFrame.applying(coordinates), display: true, animate: false)
                return try settle(window.frame.applying(coordinates), against: request.targetFrame, placement: request.placement, verifying: verifying) { frame in
                    window.setFrameOrigin(frame.applying(coordinates).origin)
                    return (window.frame.applying(coordinates), false)
                }
            }
        }
    }

    private func holds(_ request: FrameWriteRequest, turn: UUID) -> Bool { latest.withLock { table in table[request.windowID] == turn } }

    private func settle(_ requests: [FrameWriteRequest], turn: UUID, by write: (FrameWriteRequest) throws(WindowServerError) -> CGRect) -> [CGWindowID: FrameWriteOutcome] {
        Dictionary(
            uniqueKeysWithValues: requests.map { request in
                let written = holds(request, turn: turn) ? Result { () throws(WindowServerError) in try write(request) } : nil
                let outcome: FrameWriteOutcome =
                    switch written {
                    case .success(let frame): .applied(frame)
                    case .failure(let error): .failure(error)
                    case nil: .superseded
                    }
                return (request.windowID, outcome)
            })
    }

    private func settle(
        _ observed: CGRect?, against target: CGRect, placement: WindowPlacement?, verifying: Bool, move: (CGRect) throws(WindowServerError) -> (observed: CGRect?, uncertain: Bool)
    ) throws(WindowServerError) -> CGRect {
        let differs = { (lhs: CGPoint, rhs: CGPoint) in abs(lhs.x - rhs.x) > self.policy.readBackTolerance || abs(lhs.y - rhs.y) > self.policy.readBackTolerance }
        switch (observed, placement) {
        case (nil, _): throw .init(.unanswered)
        case (let frame?, nil) where verifying && (differs(frame.origin, target.origin) || differs(CGPoint(x: frame.width, y: frame.height), CGPoint(x: target.width, y: target.height))):
            throw .init(.readBack(.rect(frame)))
        case (let frame?, nil): return frame
        case (let frame?, let placement?):
            switch placement.frame(accepting: frame.size) {
            case let aligned? where differs(frame.origin, aligned.origin):
                let repaired = try move(CGRect(origin: aligned.origin, size: frame.size))
                return switch repaired.observed {
                case let observed? where (verifying || repaired.uncertain) && differs(observed.origin, aligned.origin): throw .init(.readBack(.rect(observed)))
                case let observed?: observed
                case nil: throw .init(.unanswered)
                }
            case .some: return frame
            case nil: throw .init(.readBack(.rect(frame)))
            }
        }
    }

    // --- [ENHANCED_INTERFACE]

    private func suspend(_ pid: pid_t) throws(WindowServerError) -> Bool {
        let enabled: Bool =
            switch Result(catching: { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }) {
            case .success(let enabled): enabled
            case .failure(Self.unanswered), .failure(Self.unsupported): false
            case .failure(let error): throw error
            }
        return switch enabled ? Result(catching: { () throws(WindowServerError) in try accessor.setEnhancedUserInterface(false, pid) }) : nil {
        case .success, .failure(Self.unanswered): true
        case .failure(Self.unsupported), nil: false
        case .failure(let error): throw error
        }
    }

    private func resume(_ pid: pid_t) -> WindowServerError? {
        switch Result(catching: { () throws(WindowServerError) in try accessor.setEnhancedUserInterface(true, pid) }) {
        case .success: nil
        case .failure(let error) where Self.unanswered.contains(error.reason):
            switch Result(catching: { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }) {
            case .success(true): nil
            case .success(false): error
            case .failure(let read): WindowServerError(.attempts([error, read]))
            }
        case .failure(let error): error
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array where Element == WindowServerError.Reason { fileprivate static func ~= (reasons: Self, error: WindowServerError) -> Bool { reasons.contains(error.reason) } }
