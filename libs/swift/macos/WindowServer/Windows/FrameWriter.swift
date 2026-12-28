package import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
public import CasePaths
package import Concurrency
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameWriteMode: Sendable {
    case automatic
    case positionThenSize
    case sizeThenPosition
    case tripleSet

    fileprivate func actions(from current: CGRect?, to target: CGRect, in displays: [Display], tolerance: CGFloat, isLanding: Bool) -> [WindowAccess.Action] {
        let (move, resize) = (WindowAccess.Action.position(target.origin), WindowAccess.Action.size(target.size))
        switch (self, current) {
        case (.positionThenSize, _): return [move, resize]
        case (.sizeThenPosition, _): return [resize, move]
        case (.tripleSet, _): return [resize, move, resize]
        case (.automatic, target?): return []
        case (.automatic, let frame?) where frame.origin == target.origin: return [resize]
        case (.automatic, let frame?) where frame.size == target.size: return [move]
        case (.automatic, _): break
        }
        let excess = { (rect: CGRect, bounds: CGRect) -> CGFloat in
            max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX) + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
        }
        let balance = current.flatMap { frame -> CGFloat? in
            switch displays.display(holding: frame) {
            case let area? where area.bounds.contains(target) && area.usableBounds.insetBy(dx: -tolerance, dy: -tolerance).contains(frame):
                excess(CGRect(origin: target.origin, size: frame.size), area.usableBounds) - excess(CGRect(origin: frame.origin, size: target.size), area.usableBounds)
            default: nil
            }
        }
        return switch balance ?? .zero {
        case ..<(-tolerance): [move, resize]
        case ...tolerance where isLanding: [resize, move, resize]
        default: [resize, move]
        }
    }
}

@MemberwiseInit(.package) public struct FrameWriteRequest: Hashable, Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let targetFrame: CGRect
    @Init(.package, default: 0) let ownerConnection: Int32
    @Init(default: true) public let animates: Bool
    @Init(default: nil) public let mode: FrameWriteMode?
    @Init(default: nil) public let placement: WindowPlacement?

    public init(_ window: WindowRecord, to frame: CGRect, animates: Bool = true, mode: FrameWriteMode? = nil, placement: WindowPlacement? = nil) {
        self.init(windowID: window.id, pid: window.ownerPID, targetFrame: frame, ownerConnection: window.ownerConnection, animates: animates, mode: mode, placement: placement)
    }
}

@CasePathable @dynamicMemberLookup public enum FrameWriteOutcome: Equatable, Sendable {
    case applied(CGRect)
    case superseded
    case failure(WindowServerError)

    fileprivate var needsReadBack: Bool {
        switch self {
        case .failure(let error):
            error.errors.contains { cause in
                switch cause {
                case .unansweredMayHaveRun, .recoveryPending: true
                default: false
                }
            }
        case .applied, .superseded: false
        }
    }

    public var observedFrame: CGRect? {
        switch self {
        case .applied(let frame): return frame
        case .failure(let error):
            return error.errors.reversed().lazy.prefix { $0 != .unansweredMayHaveRun }.firstNonNil { cause in
                switch cause {
                case .readBack(.rect(let frame)?): frame
                default: nil
                }
            }
        case .superseded: return nil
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

package struct ApplicationAssistance: Hashable, Sendable {
    private static let changes = AsyncLock(keyedBy: ApplicationAssistance.self)
    private static let suspensions = Mutex<[ApplicationAssistance: Set<UUID>]>([:])
    private let receiver: ObjectIdentifier
    private let process: ProcessInstance?
    fileprivate let pid: pid_t

    package init(_ worker: ProcessRequests) { (receiver, process, pid) = (ObjectIdentifier(worker), worker.identity, worker.pid) }

    fileprivate init(_ writer: FrameWriter, pid: pid_t) { (receiver, process, self.pid) = (ObjectIdentifier(writer), nil, pid) }

    package func withLock<Value, Failure: CancellableError>(_ body: () async throws(Failure) -> Value) async throws(Failure) -> Value { try await Self.changes.withLock(for: self, body) }

    package var isSuspended: Bool { Self.suspensions.withLock { $0[self] != nil } }

    package func relinquish() { Self.suspensions.withLock { $0[self] = nil } }

    fileprivate func suspend(_ turn: UUID) { _ = Self.suspensions.withLock { $0[self, default: []].insert(turn) } }

    fileprivate func endsSuspension(_ turn: UUID) -> Bool {
        Self.suspensions.withLock { held in
            switch held[self]?.remove(turn) {
            case .some where held[self]?.isEmpty == true:
                held[self] = nil
                return true
            default: return false
            }
        }
    }
}

@MemberwiseInit(.internal) package final class FrameWriter: Sendable {
    private struct Target: Hashable {
        let id: CGWindowID
        let control: Element?
    }

    private struct Batch: Sendable {
        let turn: UUID
        let policy: FrameWritePolicy
        let displays: [Display]
        let accessor: WindowAccess
    }

    private enum Turn {
        case synchronous
        case asynchronous(Task<FrameWriteReport, Never>)

        func cancel() {
            switch self {
            case .synchronous: ()
            case .asynchronous(let task): task.cancel()
            }
        }
    }

    private struct State {
        var draining: Deferred<Void, Never>?
        var turns: [UUID: Turn] = [:]
        var latest: [Target: UUID] = [:]

        mutating func admit(_ turn: UUID, targeting targets: [Target]) throws(WindowServerError) {
            switch draining {
            case .some: throw .cancelled
            case nil: latest.merge(targets.lazy.map { ($0, turn) }) { _, next in next }
            }
        }
    }

    private let state = Mutex(State())
    @Init(.internal) private let accessor: WindowAccess
    @Init(.internal, default: { await MainActor.run { NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled } }, escaping: true) private let isAssistiveTechnologyActive:
        @Sendable () async -> Bool

    @MainActor private static func localWindow(_ id: CGWindowID) -> NSWindow? { NSApp?.window(withWindowNumber: Int(id)) }

    // --- [BATCH]

    package func invalidate(windowID: CGWindowID) {
        state.withLock { $0.latest = $0.latest.filter { $0.key.id != windowID } }
        accessor.processes?.invalidate(windowID)
    }

    func close() -> Deferred<Void, Never> {
        let (drained, active) = state.withLock { held in
            let drained = held.draining ?? Deferred<Void, Never>()
            held.draining = drained
            return (drained, held.turns.values)
        }
        switch active.first {
        case nil: drained.resolve()
        case .some: active.forEach { $0.cancel() }
        }
        return drained
    }

    private func retire(_ turn: UUID, targeting targets: [Target]) {
        let drained = state.withLock { held -> Deferred<Void, Never>? in
            targets.filter { held.latest[$0] == turn }.forEach { held.latest[$0] = nil }
            held.turns[turn] = nil
            return switch held.turns.first {
            case nil: held.draining
            case .some: nil
            }
        }
        drained?.resolve()
    }

    func write(
        _ requests: some Sequence<FrameWriteRequest>, from frames: [CGWindowID: CGRect] = [:], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(),
        through accessor: WindowAccess? = nil, displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(), refused: FrameWriteReport = .init(),
        onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        let ordered = OrderedDictionary(requests.map { request in (request.windowID, request) }) { _, last in last }.values.elements
        let (turn, access) = (UUID(), accessor ?? self.accessor)
        let targets = ordered.map { Target(id: $0.windowID, control: access.control) }
        let (reports, settled) = AsyncStream<FrameWriteReport>.makeStream()
        do throws(WindowServerError) {
            try WindowServerError.checkCancellation()
            let task: Task<FrameWriteReport, Never> = try state.withLock { held throws(WindowServerError) in
                try held.admit(turn, targeting: targets)
                let task = Task { [self] in
                    defer {
                        retire(turn, targeting: targets)
                        settled.finish()
                    }
                    return await write(ordered, turn: turn, through: access, policy: policy, from: frames, motion: motion, displays: displays, clock: clock, refused: refused) { settled.yield($0) }
                }
                held.turns[turn] = .asynchronous(task)
                return task
            }
            return await withTaskCancellationHandler {
                await withTaskCancellationShield { await reports.forEach(onSettled) }
                return await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            let rejected = FrameWriteReport(
                outcomes: refused.outcomes.merging(Dictionary(uniqueKeysWithValues: ordered.map { ($0.windowID, .failure(error)) })) { _, failure in failure },
                restorationFailures: refused.restorationFailures)
            await withTaskCancellationShield { await onSettled(rejected) }
            return rejected
        }
    }

    private func write(
        _ ordered: [FrameWriteRequest], turn: UUID, through access: WindowAccess, policy: FrameWritePolicy, from frames: [CGWindowID: CGRect], motion: FrameMotion, displays: [Display]?,
        clock: some Clock<Duration>, refused: FrameWriteReport, onSettled: (FrameWriteReport) -> Void
    ) async -> FrameWriteReport {
        let own = getpid()
        let owners = Dictionary(uniqueKeysWithValues: Set(ordered.lazy.map(\.pid)).map { pid in (pid, Result { () throws(WindowServerError) in try access.incumbent(for: pid) }) })
        let (remote, local): ([FrameWriteRequest], [FrameWriteRequest]) =
            switch access.target {
            case nil where owners[own] != nil: await MainActor.run { ordered.partitioned { request in request.pid == own && Self.localWindow(request.windowID) != nil } }
            default: (ordered, [])
            }
        let areas: [Display] =
            switch displays {
            case let given?: given
            case nil where remote.contains(where: { request in request.mode ?? policy.mode == .automatic }): await Display.screens()
            case nil: []
            }
        let batch = Batch(turn: turn, policy: policy, displays: areas, accessor: access)
        return await withTaskGroup(of: FrameWriteReport.self) { group in
            Dictionary(grouping: remote, by: \.pid).forEach { pid, requests in
                group.addTask { [self] in
                    switch owners[pid] ?? .success(access) {
                    case .failure(let error): return FrameWriteReport(outcomes: failures(requests, in: batch, error))
                    case .success(let resolved):
                        return await write(requests, of: pid, in: Batch(turn: turn, policy: policy, displays: areas, accessor: resolved), from: frames, motion: motion, clock: clock)
                    }
                }
            }
            switch local.first {
            case nil: break
            case .some:
                group.addTask { [self] in
                    await FrameWriteReport(
                        outcomes: settle(local, from: frames, motion: motion, clock: clock) { [self] requests, previous in await place(requests, in: batch, isLanding: previous == nil) })
                }
            }
            switch refused.outcomes.first {
            case .some: onSettled(refused)
            case nil: ()
            }
            return await group.reduce(refused) { all, settled in
                onSettled(settled)
                return FrameWriteReport(
                    outcomes: all.outcomes.merging(settled.outcomes) { _, latest in latest }, restorationFailures: all.restorationFailures.merging(settled.restorationFailures) { _, latest in latest })
            }
        }
    }

    private func write(_ requests: [FrameWriteRequest], of pid: pid_t, in batch: Batch, from frames: [CGWindowID: CGRect], motion: FrameMotion, clock: some Clock<Duration>) async -> FrameWriteReport {
        do throws(WindowServerError) {
            let process = (try batch.accessor.workers?(pid)).map(ApplicationAssistance.init) ?? ApplicationAssistance(self, pid: pid)
            let restore: (@Sendable () async -> WindowServerError?)? =
                switch batch.policy.enhancedUserInterface {
                case .kept: nil
                case _ where await isAssistiveTechnologyActive() || !requests.contains(where: { latest(for: $0, in: batch) == batch.turn }): nil
                default: try await suspend(process, in: batch)
                }
            let outcomes = await settle(requests, from: frames, motion: motion, clock: clock) { [self] requests, previous in
                await apply(requests, of: process, in: batch) { [self] request async throws(WindowServerError) in
                    try await batch.accessor.perform(pid: request.pid, call: .action) { [self] () throws(WindowServerError) in try place(request, in: batch, steppingFrom: previous?[request.windowID])
                    }
                }
            }
            let settled = await awaitSizes(of: requests, for: process, in: batch, from: frames, after: outcomes, within: batch.policy.settlingDelays[...], clock: clock)
            let cleared = await narrow(requests, of: process, in: batch, after: settled)
            return await withTaskCancellationShield { [self] in
                let observed = await reconcile(requests, of: process, in: batch, after: cleared)
                let failure = await restore?()
                return FrameWriteReport(outcomes: observed, restorationFailures: failure.map { [pid: $0] } ?? [:])
            }
        } catch { return FrameWriteReport(outcomes: failures(requests, in: batch, error)) }
    }

    private func failures(_ requests: [FrameWriteRequest], in batch: Batch, _ error: WindowServerError) -> [CGWindowID: FrameWriteOutcome] {
        outcomes(of: requests, in: batch) { _ throws(WindowServerError) in throw error }
    }

    private func apply(
        _ requests: [FrameWriteRequest], of process: ApplicationAssistance, in batch: Batch, _ operation: @escaping @Sendable (FrameWriteRequest) async throws(WindowServerError) -> CGRect
    ) async -> [CGWindowID: FrameWriteOutcome] {
        switch requests.first {
        case nil: return [:]
        case .some:
            do throws(WindowServerError) {
                return try await process.withLock { () async throws(WindowServerError) in
                    let deliveries: [(CGWindowID, FrameWriteOutcome)] = await Array(
                        requests.async.map { [self] request in
                            let written = await Result { () async throws(WindowServerError) in
                                try requireCurrent(request, in: batch)
                                return try await operation(request)
                            }
                            return (request.windowID, outcome(written, for: request, in: batch))
                        })
                    let pending = requests.dropFirst(deliveries.count).lazy.map { [self] request in (request.windowID, outcome(.failure(.cancelled), for: request, in: batch)) }
                    return Dictionary(uniqueKeysWithValues: chain(deliveries, pending))
                }
            } catch { return failures(requests, in: batch, error) }
        }
    }

    private func settle(
        _ requests: [FrameWriteRequest], from frames: [CGWindowID: CGRect], motion: FrameMotion, clock: some Clock<Duration>,
        writing write: @escaping @Sendable ([FrameWriteRequest], _ previous: [CGWindowID: CGRect]?) async -> [CGWindowID: FrameWriteOutcome]
    ) async -> [CGWindowID: FrameWriteOutcome] {
        switch motion {
        case .instant: return await write(requests, nil)
        case .eased: break
        }
        let (still, moving) = requests.partitioned { request in request.animates && frames[request.windowID].map { frame in frame != request.targetFrame } ?? false }
        let landed = await write(still, nil)
        func animate(_ steps: some AsyncSequence<Double, Never> & Sendable) async -> [CGWindowID: FrameWriteOutcome] {
            let ticks = chain(steps.map { Double?.some($0) }, CollectionOfOne(Double?.none).async)
            let initial = (active: moving, previous: frames, outcomes: landed)
            let settled = ticks.reductions(initial) { carried, tick in
                switch tick {
                case let progress?:
                    let requests = carried.active.map { request in
                        let origin = frames[request.windowID] ?? request.targetFrame
                        return FrameWriteRequest(
                            windowID: request.windowID, pid: request.pid, targetFrame: origin.interpolated(to: request.targetFrame, at: progress), ownerConnection: request.ownerConnection,
                            mode: request.mode)
                    }
                    let outcomes = await write(requests, carried.previous)
                    let placed = outcomes.compactMapValues { outcome -> CGRect? in
                        switch outcome {
                        case .applied(let frame): frame
                        case .failure, .superseded: nil
                        }
                    }
                    switch placed.count {
                    case requests.count: return (carried.active, placed, carried.outcomes)
                    default:
                        let active = carried.active.filter { placed[$0.windowID] != nil }
                        let failed = outcomes.filter { placed[$0.key] == nil }
                        return (active, placed, carried.outcomes.merging(failed) { _, latest in latest })
                    }
                case nil: return ([], carried.previous, carried.outcomes.merging(await write(carried.active, nil)) { _, latest in latest })
                }
            }
            var last = initial
            _ = await settled.first { state in
                last = state
                return state.active.isEmpty
            }
            let cancelled = last.active.map { ($0.windowID, FrameWriteOutcome.failure(.cancelled)) }
            return last.outcomes.merging(cancelled) { completed, _ in completed }
        }
        return switch moving.first {
        case nil: landed
        case .some: await animate(motion.steps(clock: clock))
        }
    }

    // --- [LATE_SIZES]

    private func awaitSizes(
        of requests: [FrameWriteRequest], for process: ApplicationAssistance, in batch: Batch, from frames: [CGWindowID: CGRect], after outcomes: [CGWindowID: FrameWriteOutcome],
        within delays: ArraySlice<Duration>, clock: some Clock<Duration>
    ) async -> [CGWindowID: FrameWriteOutcome] {
        let late = requests.filter { request in isLate(outcomes[request.windowID], for: request, from: frames, in: batch) }
        switch (late.isEmpty, delays.first) {
        case (true, _), (false, nil): return outcomes
        case (false, let delay?):
            do throws(WindowServerError) { try await WindowServerError.catching { try await clock.sleep(for: delay) } } catch {
                return outcomes.merging(failures(late, in: batch, error), uniquingKeysWith: keepingReadBack)
            }
            let read = await apply(late, of: process, in: batch) { [self] request async throws(WindowServerError) in
                try await batch.accessor.perform(pid: request.pid, call: .action) { [self] () throws(WindowServerError) in
                    do throws(WindowServerError) { return try confirm(request, in: batch) } catch where delays.count > 1 && isLate(.failure(error), for: request, from: frames, in: batch) {
                        return try place(request, in: batch)
                    }
                }
            }
            return await awaitSizes(of: late, for: process, in: batch, from: frames, after: outcomes.merging(read, uniquingKeysWith: keepingReadBack), within: delays.dropFirst(), clock: clock)
        }
    }

    private func isLate(_ outcome: FrameWriteOutcome?, for request: FrameWriteRequest, from frames: [CGWindowID: CGRect], in batch: Batch) -> Bool {
        switch (outcome, frames[request.windowID]) {
        case (.failure(.readBack(.rect(let shown)))?, let start?):
            let kept = { (size: CGSize) in max(abs(shown.width - size.width), abs(shown.height - size.height)) <= batch.policy.readBackTolerance }
            return batch.policy.verifiesReadBack && kept(start.size) && !kept(request.targetFrame.size)
        default: return false
        }
    }

    private func confirm(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) -> CGRect {
        let read = { () throws(WindowServerError) in try batch.accessor.frame(request.windowID, request.pid) }
        return try settle(read(), for: request, in: batch, verifying: batch.policy.verifiesReadBack) { frame throws(WindowServerError) in
            try self.send(.position(frame.origin), to: request, in: batch)
            return try read()
        }
    }

    private func observed(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) -> CGRect {
        try settle(batch.accessor.frame(request.windowID, request.pid), for: request, in: batch, verifying: true)
    }

    private func keepingReadBack(_ previous: FrameWriteOutcome, _ current: FrameWriteOutcome) -> FrameWriteOutcome {
        switch (previous.observedFrame, current.observedFrame, current) {
        case (let frame?, nil, .failure(let error)) where !current.needsReadBack: .failure(error.adding([.readBack(.rect(frame))]))
        default: current
        }
    }

    private func reconcile(
        _ requests: [FrameWriteRequest], of process: ApplicationAssistance, in batch: Batch, after outcomes: [CGWindowID: FrameWriteOutcome]
    ) async -> [CGWindowID: FrameWriteOutcome] {
        let unresolved = requests.filter { outcomes[$0.windowID]?.needsReadBack == true }
        let samples = await apply(unresolved, of: process, in: batch) { [self] request async throws(WindowServerError) in
            try await batch.accessor.perform(pid: request.pid, ignoringCircuit: true) { [self] () throws(WindowServerError) in try observed(request, in: batch) }
        }
        return outcomes.merging(samples) { previous, current in
            switch (previous, current) {
            case (.failure(.unansweredMayHaveRun), .applied): current
            case (.failure(let reply), .applied(let frame)): .failure(reply.adding([.readBack(.rect(frame))]))
            case (.failure(let reply), .failure(let read)): .failure(reply.adding([read]))
            default: current
            }
        }
    }

    // --- [SIDE_DOCK]

    private func narrow(_ requests: [FrameWriteRequest], of process: ApplicationAssistance, in batch: Batch, after outcomes: [CGWindowID: FrameWriteOutcome]) async -> [CGWindowID: FrameWriteOutcome] {
        let wide = requests.filter { request in
            switch outcomes[request.windowID] {
            case .failure(.readBack(.rect(let shown)))?: isWideBesideDock(shown, for: request.targetFrame, in: batch)
            default: false
            }
        }
        let replies = await apply(wide, of: process, in: batch) { [self] request async throws(WindowServerError) in try await place(request, asideIn: batch) }
        return outcomes.merging(replies, uniquingKeysWith: keepingReadBack)
    }

    private func place(_ request: FrameWriteRequest, asideIn batch: Batch) async throws(WindowServerError) -> CGRect {
        let (target, offset) = (request.targetFrame, -batch.policy.dockRetryOffset)
        let refusal = try await batch.accessor.perform(pid: request.pid, call: .action) { [self] () throws(WindowServerError) -> WindowServerError? in
            try send(.position(target.offsetBy(dx: offset, dy: offset).origin), to: request, in: batch)
            do throws(WindowServerError) {
                try send(.size(target.size), to: request, in: batch)
                return nil
            } catch where !error.errors.contains(.unansweredMayHaveRun) { return error }
        }
        let restored: Result<CGRect, WindowServerError> = await withTaskCancellationShield { [self] in
            do throws(WindowServerError) {
                return try await batch.accessor.perform(pid: request.pid, ignoringCircuit: true, call: .action) { [self] () throws(WindowServerError) in
                    try send(.position(target.origin), to: request, in: batch)
                    return Result { () throws(WindowServerError) in
                        switch refusal {
                        case nil: try confirm(request, in: batch)
                        case .some: try observed(request, in: batch)
                        }
                    }
                }
            } catch where error.errors.contains(.unansweredMayHaveRun) { return .failure(error) } catch { return .failure(.recoveryPending(error.errors)) }
        }
        return switch (refusal, restored) {
        case (nil, _): try restored.get()
        case (let failure?, .success(let frame)): throw failure.adding([.readBack(.rect(frame))])
        case (let failure?, .failure(let error)): throw failure.adding([error])
        }
    }

    private func isWideBesideDock(_ shown: CGRect, for target: CGRect, in batch: Batch) -> Bool {
        let tolerance = batch.policy.readBackTolerance
        let isBeside =
            batch.displays.display(holding: target).map { (area: Display) -> Bool in
                let (whole, usable) = (area.bounds, area.usableBounds)
                return (usable.minX > whole.minX && target.minX - usable.minX <= tolerance) || (usable.maxX < whole.maxX && usable.maxX - target.maxX <= tolerance)
            } ?? false
        return batch.policy.verifiesReadBack && batch.policy.dockRetryOffset > 0 && isBeside && shown.width.rounded() > target.width.rounded()
    }

    // --- [WRITES]

    func write(_ target: CGRect, to windowID: CGWindowID, pid: pid_t) throws(WindowServerError) -> CGRect {
        let turn = UUID()
        let targets = [Target(id: windowID, control: accessor.control)]
        try state.withLock { held throws(WindowServerError) in
            try held.admit(turn, targeting: targets)
            held.turns[turn] = .synchronous
        }
        defer { retire(turn, targeting: targets) }
        let batch = try Batch(turn: turn, policy: .init(), displays: [], accessor: accessor.incumbent(for: pid))
        let request = FrameWriteRequest(windowID: windowID, pid: pid, targetFrame: target)
        var submitted = false
        do throws(WindowServerError) { return try place(request, in: batch) { submitted = true } } catch .unansweredMayHaveRun {
            do throws(WindowServerError) { return try withTaskCancellationShield { () throws(WindowServerError) in try observed(request, in: batch) } } catch {
                throw WindowServerError.unansweredMayHaveRun.adding([error])
            }
        } catch where submitted { throw WindowServerError.unansweredMayHaveRun.adding([error]) }
    }

    private func send(_ action: WindowAccess.Action, to request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) {
        try requireCurrent(request, in: batch)
        do throws(WindowServerError) { try batch.accessor.send(action, request.windowID, request.pid) } catch .accessibility(let status) where status.code == .cannotComplete {
            throw .unansweredMayHaveRun
        }
    }

    private func place(_ request: FrameWriteRequest, in batch: Batch, steppingFrom previous: CGRect? = nil, submitted: () -> Void = {}) throws(WindowServerError) -> CGRect {
        let mode = request.mode ?? batch.policy.mode
        let current =
            switch (previous, mode) {
            case (nil, .automatic): try batch.accessor.frame(request.windowID, request.pid)
            default: previous
            }
        let actions = mode.actions(from: current, to: request.targetFrame, in: batch.displays, tolerance: batch.policy.readBackTolerance, isLanding: previous == nil)
        let refusal = actions.firstNonNil { action -> WindowServerError? in
            do throws(WindowServerError) {
                try send(action, to: request, in: batch)
                submitted()
                return nil
            } catch { return error }
        }
        return switch (refusal, previous) {
        case (let failure?, _): throw failure
        case (nil, .some): request.targetFrame
        case (nil, nil): try confirm(request, in: batch)
        }
    }

    @MainActor private func place(_ requests: [FrameWriteRequest], in batch: Batch, isLanding: Bool) -> [CGWindowID: FrameWriteOutcome] {
        let coordinates = CGAffineTransform.quartzToAppKit
        return outcomes(of: requests, in: batch) { request throws(WindowServerError) in
            try requireCurrent(request, in: batch)
            switch Self.localWindow(request.windowID) {
            case nil: throw WindowServerError.absent
            case let window?:
                window.setFrame(request.targetFrame.applying(coordinates), display: true, animate: false)
                return try settle(window.frame.applying(coordinates), for: request, in: batch, verifying: isLanding && batch.policy.verifiesReadBack) { frame throws(WindowServerError) in
                    try self.requireCurrent(request, in: batch)
                    window.setFrameOrigin(frame.applying(coordinates).origin)
                    return window.frame.applying(coordinates)
                }
            }
        }
    }

    private func latest(for request: FrameWriteRequest, in batch: Batch) -> UUID? { state.withLock { $0.latest[Target(id: request.windowID, control: batch.accessor.control)] } }

    private func requireCurrent(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        switch latest(for: request, in: batch) {
        case batch.turn?: ()
        default: throw .cancelled
        }
    }

    private func outcome(_ written: Result<CGRect, WindowServerError>, for request: FrameWriteRequest, in batch: Batch) -> FrameWriteOutcome {
        switch (latest(for: request, in: batch), written) {
        case (batch.turn?, .success(let frame)): .applied(frame)
        case (batch.turn?, .failure(let error)): .failure(error)
        default: .superseded
        }
    }

    private func outcomes(of requests: [FrameWriteRequest], in batch: Batch, by write: (FrameWriteRequest) throws(WindowServerError) -> CGRect) -> [CGWindowID: FrameWriteOutcome] {
        Dictionary(
            uniqueKeysWithValues: requests.map { request in
                let written = Result { () throws(WindowServerError) in try write(request) }
                return (request.windowID, outcome(written, for: request, in: batch))
            })
    }

    private func settle(
        _ observed: CGRect?, for request: FrameWriteRequest, in batch: Batch, verifying: Bool, move: ((CGRect) throws(WindowServerError) -> CGRect?)? = nil
    ) throws(WindowServerError) -> CGRect {
        let (target, tolerance) = (request.targetFrame, batch.policy.readBackTolerance)
        let differs = { (lhs: CGPoint, rhs: CGPoint) in max(abs(lhs.x - rhs.x), abs(lhs.y - rhs.y)) > tolerance }
        switch (observed, request.placement) {
        case (nil, _): throw .unanswered
        case (let frame?, nil) where verifying && (differs(frame.origin, target.origin) || max(abs(frame.width - target.width), abs(frame.height - target.height)) > tolerance):
            throw .readBack(.rect(frame))
        case (let frame?, nil): return frame
        case (let frame?, let placement?):
            switch (placement.frame(accepting: frame.size), move) {
            case (let aligned?, let move?) where differs(frame.origin, aligned.origin):
                switch try move(CGRect(origin: aligned.origin, size: frame.size)) {
                case let repaired?:
                    return switch placement.frame(accepting: repaired.size) {
                    case let final? where !verifying || !differs(repaired.origin, final.origin): repaired
                    default: throw .readBack(.rect(repaired))
                    }
                case nil: throw .unanswered
                }
            case (let aligned?, _) where !differs(frame.origin, aligned.origin): return frame
            default: throw .readBack(.rect(frame))
            }
        }
    }

    // --- [ENHANCED_INTERFACE]

    private func suspend(_ process: ApplicationAssistance, in batch: Batch) async throws(WindowServerError) -> (@Sendable () async -> WindowServerError?)? {
        try await process.withLock { () async throws(WindowServerError) in
            let disabled =
                switch process.isSuspended {
                case true: true
                case false: try await switchOff(process.pid, through: batch.accessor)
                }
            switch (disabled, batch.policy.enhancedUserInterface) {
            case (true, .suspended):
                process.suspend(batch.turn)
                return { [self] in await resume(process, in: batch) }
            case (true, .disabled): process.relinquish()
            default: ()
            }
            return nil
        }
    }

    private func switchOff(_ pid: pid_t, through accessor: WindowAccess) async throws(WindowServerError) -> Bool {
        do throws(WindowServerError) {
            return try await accessor.perform(pid: pid, call: .action) { () throws(WindowServerError) in
                switch try accessor.enhancedUserInterface(pid) {
                case true:
                    try accessor.setEnhancedUserInterface(false, pid)
                    return true
                case false: return false
                }
            }
        } catch .unansweredMayHaveRun { return true } catch .unanswered, .notOpen { return false } catch .accessibility(let status)
            where status.code == .attributeUnsupported || status.code == .notImplemented
        { return false }
    }

    private func resume(_ process: ApplicationAssistance, in batch: Batch) async -> WindowServerError? {
        do throws(WindowServerError) {
            try await process.withLock { () async throws(WindowServerError) in
                switch process.endsSuspension(batch.turn) {
                case true: try await Self.switchOn(process.pid, through: batch.accessor)
                case false: ()
                }
            }
            return nil
        } catch .noSuchProcess { return nil } catch { return error }
    }

    private static func switchOn(_ pid: pid_t, through accessor: WindowAccess) async throws(WindowServerError) {
        do throws(WindowServerError) {
            try await accessor.perform(pid: pid, ignoringCircuit: true, call: .action) { () throws(WindowServerError) in try accessor.setEnhancedUserInterface(true, pid) }
        } catch where error == .unansweredMayHaveRun || error == .unanswered || error == .accessibility(.init(.cannotComplete)) {
            let read = await Result { () async throws(WindowServerError) in
                try await accessor.perform(pid: pid, ignoringCircuit: true) { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }
            }
            switch read {
            case .success(true): ()
            case .success(false): throw error
            case .failure(let refusal): throw error.adding([refusal])
            }
        }
    }
}
