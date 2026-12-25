internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
public import CasePaths
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import OrderedCollections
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
            displays.display(holding: current).flatMap { (area: Display) -> CGFloat? in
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

@MemberwiseInit(.package) public struct FrameWriteRequest: Hashable, Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let targetFrame: CGRect
    @Init(default: true) public let animates: Bool
    @Init(default: nil) public let mode: FrameWriteMode?
    @Init(default: nil) public let placement: WindowPlacement?

    public init(_ window: WindowRecord, to frame: CGRect, animates: Bool = true, mode: FrameWriteMode? = nil, placement: WindowPlacement? = nil) {
        self.init(windowID: window.id, pid: window.ownerPID, targetFrame: frame, animates: animates, mode: mode, placement: placement)
    }
}

@CasePathable @dynamicMemberLookup public enum FrameWriteOutcome: Equatable, Sendable {
    case applied(CGRect)
    case superseded
    case failure(WindowServerError)

    var shown: CGRect? {
        switch self {
        case .applied(let frame), .failure(.readBack(.rect(let frame)?)): frame
        case .superseded, .failure: nil
        }
    }
}

@MemberwiseInit(.public) public struct FrameWriteReport: Sendable {
    @Init(.public) public fileprivate(set) var outcomes: [CGWindowID: FrameWriteOutcome] = [:]
    @Init(.public) public fileprivate(set) var restorationFailures: [pid_t: WindowServerError] = [:]
}

@MemberwiseInit(.public) public struct FrameWritePolicy: Equatable, Sendable {
    public enum EnhancedUserInterface: Sendable {
        case kept
        case suspended
        case disabled
    }

    public var mode: FrameWriteMode = .automatic
    public var enhancedUserInterface: EnhancedUserInterface = EnhancedUserInterface.suspended
    public var verifiesReadBack: Bool = true
    public var readBackTolerance: CGFloat = 2
    public var settlingDelays: [Duration] = [.milliseconds(150), .milliseconds(150)]
    public var dockRetryOffset: CGFloat = 4
}

@MemberwiseInit(.package) package final class FrameWriter: Sendable {
    private struct Batch: Sendable {
        let turn: UUID
        let policy: FrameWritePolicy
        let displays: [Display]
        let accessor: AXWindowAccess
    }

    private static let unanswered: [WindowServerError] = [.unanswered, .unansweredMayHaveRun, .accessibility(AccessibilityStatus(.cannotComplete))]
    private static let unsupported: [WindowServerError] = [.notOpen, .accessibility(AccessibilityStatus(.attributeUnsupported)), .accessibility(AccessibilityStatus(.notImplemented))]

    private let locks = AsyncLock(keyedBy: pid_t.self)
    private let latest = Mutex<[CGWindowID: UUID]>([:])
    private let suspensions = Mutex<[pid_t: Int]>([:])
    @Init(.package) private let accessor: AXWindowAccess
    @Init(.package, default: { await MainActor.run { NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled } }, escaping: true) private let isAssistiveTechnologyActive:
        @Sendable () async -> Bool

    @MainActor private static func localWindow(_ id: CGWindowID) -> NSWindow? { NSApp?.window(withWindowNumber: Int(id)) }

    // --- [BATCH]

    package func invalidate(windowID: CGWindowID) { latest.withLock { table in table[windowID] = nil } }

    package func write(
        _ requests: some Sequence<FrameWriteRequest>, from frames: [CGWindowID: CGRect] = [:], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(),
        through accessor: AXWindowAccess? = nil, displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(), onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        let ordered = OrderedDictionary(requests.map { request in (request.windowID, request) }) { _, last in last }.values.elements
        let own = ordered.filter { request in request.pid == getpid() }.map(\.windowID)
        let local = own.isEmpty ? [] : await MainActor.run { Set(own.filter { id in Self.localWindow(id) != nil }) }
        let areas: [Display] =
            switch displays {
            case let given?: given
            case nil where ordered.contains(where: { request in !local.contains(request.windowID) && request.mode ?? policy.mode == .automatic }): await Display.screens()
            case nil: []
            }
        let batch = Batch(turn: UUID(), policy: policy, displays: areas, accessor: accessor ?? self.accessor)
        latest.withLock { table in table.merge(ordered.map { request in (request.windowID, batch.turn) }) { _, turn in turn } }
        defer { latest.withLock { table in table = table.filter { _, held in held != batch.turn } } }
        let groups = Dictionary(grouping: ordered) { request in local.contains(request.windowID) ? nil : request.pid }
        return await withTaskGroup(of: FrameWriteReport.self) { group in
            groups.forEach { pid, requests in
                group.addTask { [self] in
                    switch pid {
                    case let pid?: await write(requests, of: pid, in: batch, from: frames, motion: motion, clock: clock)
                    case nil:
                        await FrameWriteReport(
                            outcomes: settle(requests, from: frames, motion: motion, clock: clock) { requests, previous in await place(requests, in: batch, isLanding: previous == nil) })
                    }
                }
            }
            return await group.reduce(into: FrameWriteReport()) { all, settled in
                all.outcomes.merge(settled.outcomes) { _, latest in latest }
                all.restorationFailures.merge(settled.restorationFailures) { _, latest in latest }
                await onSettled(settled)
            }
        }
    }

    private func write(_ requests: [FrameWriteRequest], of pid: pid_t, in batch: Batch, from frames: [CGWindowID: CGRect], motion: FrameMotion, clock: some Clock<Duration>) async -> FrameWriteReport {
        let refused = { (requests: [FrameWriteRequest], refusal: WindowServerError) in self.outcomes(of: requests, in: batch) { _ throws(WindowServerError) in throw refusal } }
        let switchesOff = batch.policy.enhancedUserInterface == .kept ? false : !(await isAssistiveTechnologyActive())
        let suspended =
            switchesOff && requests.contains { request in holds(request, in: batch) }
            ? await suspend(pid, through: batch.accessor, owing: batch.policy.enhancedUserInterface == .suspended) : .success(false)
        switch suspended {
        case .failure(let refusal): return FrameWriteReport(outcomes: refused(requests, refusal))
        case .success(let isSuspended):
            let outcomes = await settle(requests, from: frames, motion: motion, clock: clock) { requests, previous in
                switch await exclusively(
                    on: pid,
                    { () async throws(WindowServerError) in
                        try await batch.accessor.perform(pid: pid) { [self] in previous.map { previous in step(requests, from: previous, in: batch) } ?? land(requests, in: batch) }
                    })
                {
                case .success(let outcomes): outcomes
                case .failure(let refusal): refused(requests, refusal)
                }
            }
            let settled = await awaitSizes(of: requests, pid: pid, in: batch, from: frames, after: outcomes, within: batch.policy.settlingDelays[...], clock: clock)
            let cleared = await narrow(requests, of: pid, in: batch, after: settled)
            let failure = isSuspended ? await withTaskCancellationShield { await self.resume(pid, through: batch.accessor) } : nil
            return FrameWriteReport(outcomes: cleared, restorationFailures: failure.map { failure in [pid: failure] } ?? [:])
        }
    }

    private func exclusively<Value>(on pid: pid_t, _ body: () async throws(WindowServerError) -> Value) async -> Result<Value, WindowServerError> {
        await Result { () async throws(WindowServerError) in try await locks.withLock(for: pid, body) }
    }

    private func settle(
        _ requests: [FrameWriteRequest], from frames: [CGWindowID: CGRect], motion: FrameMotion, clock: some Clock<Duration>,
        writing write: ([FrameWriteRequest], _ previous: [CGWindowID: CGRect]?) async -> [CGWindowID: FrameWriteOutcome]
    ) async -> [CGWindowID: FrameWriteOutcome] {
        let (still, moving) = requests.partitioned { request in request.animates && motion != .instant && frames[request.windowID].map { frame in frame != request.targetFrame } ?? false }
        let landed = still.isEmpty ? [:] : await write(still, nil)
        var (active, previous) = (moving, frames)
        var steps = motion.steps(clock: clock).makeAsyncIterator()
        while !active.isEmpty, let progress = await steps.next(isolation: #isolation) {
            let requests = active.map { request in
                FrameWriteRequest(
                    windowID: request.windowID, pid: request.pid, targetFrame: (frames[request.windowID] ?? request.targetFrame).interpolated(to: request.targetFrame, at: progress), mode: request.mode
                )
            }
            let outcomes = await write(requests, previous)
            previous.merge(requests.map { request in (request.windowID, request.targetFrame) }) { _, latest in latest }
            active = active.filter { request in outcomes[request.windowID]?.applied != nil }
        }
        return moving.isEmpty ? landed : landed.merging(await write(moving, nil)) { _, latest in latest }
    }

    // --- [LATE_SIZES]

    private func awaitSizes(
        of requests: [FrameWriteRequest], pid: pid_t, in batch: Batch, from frames: [CGWindowID: CGRect], after outcomes: [CGWindowID: FrameWriteOutcome], within delays: ArraySlice<Duration>,
        clock: some Clock<Duration>
    ) async -> [CGWindowID: FrameWriteOutcome] {
        let late = requests.filter { request in isLate(outcomes[request.windowID], for: request, from: frames, in: batch) }
        switch (late.isEmpty, delays.first) {
        case (true, _), (false, nil): return outcomes
        case (false, let delay?):
            let read = await Result { () async throws(WindowServerError) -> [CGWindowID: FrameWriteOutcome] in
                try await WindowServerError.catching { try await clock.sleep(for: delay) }
                return try await exclusively(on: pid) { () async throws(WindowServerError) in
                    try await batch.accessor.perform(pid: pid) { [self] in
                        let read = self.outcomes(of: late, in: batch) { request throws(WindowServerError) in try confirm(request, in: batch) }
                        let refused = delays.count > 1 ? late.filter { request in isLate(read[request.windowID], for: request, from: frames, in: batch) } : []
                        return refused.isEmpty ? read : read.merging(land(refused, in: batch)) { _, latest in latest }
                    }
                }.get()
            }
            return switch read {
            case .success(let read): await awaitSizes(of: late, pid: pid, in: batch, from: frames, after: outcomes.merging(read) { _, latest in latest }, within: delays.dropFirst(), clock: clock)
            case .failure: outcomes
            }
        }
    }

    private func isLate(_ outcome: FrameWriteOutcome?, for request: FrameWriteRequest, from frames: [CGWindowID: CGRect], in batch: Batch) -> Bool {
        let shown = outcome?.shown?.size
        let isShown = { (size: CGSize) -> Bool in shown.map { shown in max(abs(shown.width - size.width), abs(shown.height - size.height)) <= batch.policy.readBackTolerance } ?? false }
        let keepsItsSize = frames[request.windowID].map { frame in isShown(frame.size) } ?? true
        return batch.policy.verifiesReadBack && shown != nil && keepsItsSize && !isShown(request.targetFrame.size)
    }

    private func confirm(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) -> CGRect {
        let read = { () throws(WindowServerError) -> CGRect? in try batch.accessor.frame(request.windowID, request.pid) }
        return try settle(read(), against: request.targetFrame, placement: request.placement, policy: batch.policy, verifying: true) { frame throws(WindowServerError) in
            try batch.accessor.writeFrameAttribute(.position, .rect(frame), request.windowID, request.pid)
            return (try read(), false)
        }
    }

    // --- [SIDE_DOCK]

    private func narrow(_ requests: [FrameWriteRequest], of pid: pid_t, in batch: Batch, after outcomes: [CGWindowID: FrameWriteOutcome]) async -> [CGWindowID: FrameWriteOutcome] {
        let wide = requests.filter { request in isWideBesideDock(outcomes[request.windowID]?.shown, for: request.targetFrame, in: batch) }
        switch wide.isEmpty {
        case true: return outcomes
        case false:
            let retried = await exclusively(on: pid) { () async throws(WindowServerError) in
                try await batch.accessor.perform(pid: pid) { [self] in self.outcomes(of: wide, in: batch) { request throws(WindowServerError) in try place(request, asideIn: batch) } }
            }
            return switch retried {
            case .success(let read): outcomes.merging(read) { prior, latest in latest.shown == nil ? prior : latest }
            case .failure: outcomes
            }
        }
    }

    private func place(_ request: FrameWriteRequest, asideIn batch: Batch) throws(WindowServerError) -> CGRect {
        let (target, offset) = (request.targetFrame, -batch.policy.dockRetryOffset)
        let writes: [(attribute: NSAccessibility.Attribute, frame: CGRect)] = [(.position, target.offsetBy(dx: offset, dy: offset)), (.size, target), (.position, target)]
        _ = try writes.map { attribute, frame throws(WindowServerError) in
            try WindowServerError.checkCancellation()
            try batch.accessor.writeFrameAttribute(attribute, .rect(frame), request.windowID, request.pid)
        }
        return try confirm(request, in: batch)
    }

    private func isWideBesideDock(_ shown: CGRect?, for target: CGRect, in batch: Batch) -> Bool {
        let tolerance = batch.policy.readBackTolerance
        let isBeside =
            batch.displays.display(holding: target).map { (area: Display) -> Bool in
                let (whole, usable) = (area.bounds, area.usableBounds)
                return (usable.minX > whole.minX && target.minX - usable.minX <= tolerance) || (usable.maxX < whole.maxX && usable.maxX - target.maxX <= tolerance)
            } ?? false
        return batch.policy.verifiesReadBack && batch.policy.dockRetryOffset > 0 && isBeside && shown.map { shown in shown.width.rounded() > target.width.rounded() } ?? false
    }

    // --- [WRITES]

    package func write(
        _ target: CGRect, to windowID: CGWindowID, pid: pid_t, mode: FrameWriteMode? = nil, displays: [Display] = [], placement: WindowPlacement? = nil, policy: FrameWritePolicy = .init(),
        through accessor: AXWindowAccess? = nil
    ) throws(WindowServerError) -> CGRect {
        let accessor = accessor ?? self.accessor
        let resolved = mode ?? policy.mode
        let before: CGRect? = resolved == .automatic ? try accessor.frame(windowID, pid) : nil
        let attributes = resolved.attributes(from: before, to: target, in: displays, tolerance: policy.readBackTolerance)
        let write = { (attribute: NSAccessibility.Attribute, frame: CGRect) throws(WindowServerError) -> Bool in
            try WindowServerError.checkCancellation()
            return switch Result(catching: { () throws(WindowServerError) in try accessor.writeFrameAttribute(attribute, .rect(frame), windowID, pid) }) {
            case .success: false
            case .failure(Self.unanswered): true
            case .failure(let error): throw error
            }
        }
        let uncertain = try attributes.map { attribute throws(WindowServerError) in try write(attribute, target) }.contains(true)
        let observed = try attributes.isEmpty ? before : accessor.frame(windowID, pid)
        return try settle(observed, against: target, placement: placement, policy: policy, verifying: policy.verifiesReadBack || uncertain) { frame throws(WindowServerError) in
            let refused = try write(.position, frame)
            return (try accessor.frame(windowID, pid), refused)
        }
    }

    private func land(_ requests: [FrameWriteRequest], in batch: Batch) -> [CGWindowID: FrameWriteOutcome] {
        outcomes(of: requests, in: batch) { request throws(WindowServerError) in
            try write(
                request.targetFrame, to: request.windowID, pid: request.pid, mode: request.mode, displays: batch.displays, placement: request.placement, policy: batch.policy, through: batch.accessor)
        }
    }

    private func step(_ requests: [FrameWriteRequest], from previous: [CGWindowID: CGRect], in batch: Batch) -> [CGWindowID: FrameWriteOutcome] {
        outcomes(of: requests, in: batch) { request throws(WindowServerError) in
            let mode = request.mode ?? batch.policy.mode
            let attributes = mode.attributes(from: previous[request.windowID], to: request.targetFrame, in: batch.displays, tolerance: batch.policy.readBackTolerance)
            _ = try (mode == .automatic ? Array(attributes.uniqued()) : attributes).map { attribute throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                try batch.accessor.writeFrameAttribute(attribute, .rect(request.targetFrame), request.windowID, request.pid)
            }
            return request.targetFrame
        }
    }

    @MainActor private func place(_ requests: [FrameWriteRequest], in batch: Batch, isLanding: Bool) -> [CGWindowID: FrameWriteOutcome] {
        let coordinates = CGAffineTransform.quartzToAppKit
        return outcomes(of: requests, in: batch) { request throws(WindowServerError) in
            try WindowServerError.checkCancellation()
            switch Self.localWindow(request.windowID) {
            case nil: throw WindowServerError.absent
            case let window?:
                window.setFrame(request.targetFrame.applying(coordinates), display: true, animate: false)
                return try settle(
                    window.frame.applying(coordinates), against: request.targetFrame, placement: request.placement, policy: batch.policy, verifying: isLanding && batch.policy.verifiesReadBack
                ) { frame in
                    window.setFrameOrigin(frame.applying(coordinates).origin)
                    return (window.frame.applying(coordinates), false)
                }
            }
        }
    }

    private func holds(_ request: FrameWriteRequest, in batch: Batch) -> Bool { latest.withLock { table in table[request.windowID] == batch.turn } }

    private func outcomes(of requests: [FrameWriteRequest], in batch: Batch, by write: (FrameWriteRequest) throws(WindowServerError) -> CGRect) -> [CGWindowID: FrameWriteOutcome] {
        Dictionary(
            uniqueKeysWithValues: requests.map { request in
                let written = holds(request, in: batch) ? Result { () throws(WindowServerError) in try write(request) } : nil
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
        _ observed: CGRect?, against target: CGRect, placement: WindowPlacement?, policy: FrameWritePolicy, verifying: Bool,
        move: (CGRect) throws(WindowServerError) -> (observed: CGRect?, uncertain: Bool)
    ) throws(WindowServerError) -> CGRect {
        let differs = { (lhs: CGPoint, rhs: CGPoint) in abs(lhs.x - rhs.x) > policy.readBackTolerance || abs(lhs.y - rhs.y) > policy.readBackTolerance }
        switch (observed, placement) {
        case (nil, _): throw .unanswered
        case (let frame?, nil) where verifying && (differs(frame.origin, target.origin) || differs(CGPoint(x: frame.width, y: frame.height), CGPoint(x: target.width, y: target.height))):
            throw .readBack(.rect(frame))
        case (let frame?, nil): return frame
        case (let frame?, let placement?):
            switch placement.frame(accepting: frame.size) {
            case let aligned? where differs(frame.origin, aligned.origin):
                let repaired = try move(CGRect(origin: aligned.origin, size: frame.size))
                return switch repaired.observed {
                case let observed? where (verifying || repaired.uncertain) && differs(observed.origin, aligned.origin): throw .readBack(.rect(observed))
                case let observed?: observed
                case nil: throw .unanswered
                }
            case .some: return frame
            case nil: throw .readBack(.rect(frame))
            }
        }
    }

    // --- [ENHANCED_INTERFACE]

    private func suspend(_ pid: pid_t, through accessor: AXWindowAccess, owing isOwed: Bool) async -> Result<Bool, WindowServerError> {
        await exclusively(on: pid) { () async throws(WindowServerError) in
            try await accessor.perform(pid: pid) { [self] () throws(WindowServerError) in
                let isHeld = suspensions.withLock { held in
                    held[pid]? += isOwed ? 1 : 0
                    return held[pid] != nil
                }
                let isOff = try isHeld ? true : switchOff(pid, through: accessor, owing: isOwed)
                return isOff && isOwed
            }
        }
    }

    private func switchOff(_ pid: pid_t, through accessor: AXWindowAccess, owing isOwed: Bool) throws(WindowServerError) -> Bool {
        switch Result(catching: { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }) {
        case .success(false), .failure(Self.unanswered), .failure(Self.unsupported): return false
        case .failure(let error): throw error
        case .success(true):
            suspensions.withLock { held in held[pid] = isOwed ? 1 : nil }
            do throws(WindowServerError) {
                try accessor.setEnhancedUserInterface(false, pid)
                return true
            } catch where Self.unanswered.contains(error) { return true } catch {
                suspensions.withLock { held in held[pid] = nil }
                switch error {
                case Self.unsupported: return false
                default: throw error
                }
            }
        }
    }

    private func resume(_ pid: pid_t, through accessor: AXWindowAccess) async -> WindowServerError? {
        let restored = await exclusively(on: pid) { () async throws(WindowServerError) in
            let isLast = suspensions.withLock { held in
                held[pid]? -= 1
                return held[pid] == 0
            }
            switch isLast {
            case true: try await accessor.perform(pid: pid, ignoringCircuit: true) { () throws(WindowServerError) in try Self.switchOn(pid, through: accessor) }
            case false: ()
            }
        }
        switch restored {
        case .success, .failure(.noSuchProcess):
            suspensions.withLock { held in held = held.filter { owner, count in owner != pid || count > 0 } }
            return nil
        case .failure(let error): return error
        }
    }

    private static func switchOn(_ pid: pid_t, through accessor: AXWindowAccess) throws(WindowServerError) {
        do throws(WindowServerError) { try accessor.setEnhancedUserInterface(true, pid) } catch where unanswered.contains(error) {
            let read = Result { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }
            switch read {
            case .success(true): ()
            case .success(false): throw error
            case .failure(let refusal): throw error.adding([refusal])
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Array where Element == WindowServerError { fileprivate static func ~= (reasons: Self, error: WindowServerError) -> Bool { reasons.contains(error) } }
