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
public import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameWriteMode: String, Codable, Hashable, Sendable {
    case automatic
    case positionThenSize
    case sizeThenPosition
    case tripleSet

    fileprivate func actions(from current: CGRect?, to target: CGRect, in displays: [Display], tolerance: CGFloat, isLanding: Bool) -> [WindowAccess.Action] {
        let (move, resize) = (WindowAccess.Action.position(target.origin), WindowAccess.Action.size(target.size))
        let excess = { (rect: CGRect, bounds: CGRect) -> CGFloat in
            max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX) + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
        }
        func balance(_ frame: CGRect) -> CGFloat? {
            displays.display(holding: frame).flatMap { area in
                area.bounds.contains(target) && area.usableBounds.insetBy(dx: -tolerance, dy: -tolerance).contains(frame)
                    ? excess(CGRect(origin: target.origin, size: frame.size), area.usableBounds) - excess(CGRect(origin: frame.origin, size: target.size), area.usableBounds) : nil
            }
        }
        return switch (self, current) {
        case (.positionThenSize, _): [move, resize]
        case (.sizeThenPosition, _): [resize, move]
        case (.tripleSet, _): [resize, move, resize]
        case (.automatic, target?): []
        case (.automatic, let frame?) where frame.origin == target.origin: [resize]
        case (.automatic, let frame?) where frame.size == target.size: [move]
        case (.automatic, _):
            switch current.flatMap(balance) ?? .zero {
            case ..<(-tolerance): [move, resize]
            case ...tolerance where isLanding: [resize, move, resize]
            default: [resize, move]
            }
        }
    }
}

@MemberwiseInit(.package) public struct FrameWriteRequest: Hashable, Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    @Init(.package) public private(set) var targetFrame: CGRect
    @Init(.package, default: 0) let ownerConnection: Int32
    @Init(default: true) public let animates: Bool
    @Init(default: nil) public let mode: FrameWriteMode?
    @Init(default: nil) public let placement: WindowPlacement?
    @Init(default: nil) package let expectedProcess: ProcessInstance?

    public init(_ window: WindowRecord, to frame: CGRect, animates: Bool = true, mode: FrameWriteMode? = nil, placement: WindowPlacement? = nil, expectedProcess: ProcessInstance? = nil) {
        self.init(
            windowID: window.id, pid: window.ownerPID, targetFrame: frame, ownerConnection: window.ownerConnection, animates: animates, mode: mode, placement: placement,
            expectedProcess: expectedProcess)
    }

    fileprivate var owner: WindowOwner { WindowOwner(pid: pid, connection: ownerConnection, process: expectedProcess) }

    func aimed(at frame: CGRect) -> Self {
        var next = self
        next.targetFrame = frame
        return next
    }
}

@CasePathable @dynamicMemberLookup public enum FrameWriteOutcome: Equatable, Sendable {
    case applied(CGRect)
    case superseded
    case failure(WindowServerError)

    public var observedFrame: CGRect? { self[case: \.applied] ?? self[case: \.failure]?.lastFrameEvidence?.shownFrame }
    var result: Result<CGRect, WindowServerError> { self[case: \.applied].map(Result.success) ?? .failure(self[case: \.failure] ?? .cancelled) }

    fileprivate var needsReadBack: Bool {
        self[case: \.failure]?.errors.contains { failure in
            switch failure.cause {
            case .unansweredMayHaveRun, .recoveryPending: true
            default: false
            }
        } == true
    }
}

@MemberwiseInit(.public) public struct FrameWriteReport: Sendable {
    @Init(.public) public fileprivate(set) var outcomes: [CGWindowID: FrameWriteOutcome] = [:]
    @Init(.public) public fileprivate(set) var restorationFailures: [pid_t: WindowServerError] = [:]
}

@MemberwiseInit(.public) public struct FrameWritePolicy: Codable, Hashable, Sendable {
    public enum EnhancedUserInterface: String, Codable, Hashable, Sendable {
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

    public func matches(_ observed: CGRect, expected: CGRect) -> Bool {
        observed.isFiniteNonEmpty && expected.isFiniteNonEmpty && matches(observed.origin, expected: expected.origin) && matches(observed.size, expected: expected.size)
    }

    func matches(_ observed: CGPoint, expected: CGPoint) -> Bool { max(abs(observed.x - expected.x), abs(observed.y - expected.y)) <= readBackTolerance }
    func matches(_ observed: CGSize, expected: CGSize) -> Bool { max(abs(observed.width - expected.width), abs(observed.height - expected.height)) <= readBackTolerance }
}

package struct ApplicationAssistance: Hashable, Sendable {
    private struct Claim: Sendable {
        weak var worker: ProcessRequests?
        let first: UUID
        var turns: Set<UUID>
        let unsubscribe: (@Sendable () -> Void)?
    }

    private static let changes = AsyncLock(keyedBy: ApplicationAssistance.self)
    private static let claims = Mutex<[ApplicationAssistance: Claim]>([:])

    private let receiver: ObjectIdentifier
    private let process: ProcessInstance?
    fileprivate let pid: pid_t

    package init(_ worker: ProcessRequests) { (receiver, process, pid) = (ObjectIdentifier(worker), worker.identity, worker.pid) }
    fileprivate init(_ writer: FrameWriter, pid: pid_t) { (receiver, process, self.pid) = (ObjectIdentifier(writer), nil, pid) }

    package var isSuspended: Bool { Self.claims.withLock { $0[self]?.turns.isEmpty == false } }
    package var restorationPending: Bool { Self.claims.withLock { $0[self]?.turns.isEmpty == true } }

    package func withLock<Value, Failure: CancellableError>(_ body: () async throws(Failure) -> Value) async throws(Failure) -> Value { try await Self.changes.withLock(for: self, body) }
    package func withLock<Value>(_ body: () async -> Value) async throws(CancellationError) -> Value { try await Self.changes.withLock(for: self, body) }

    package func relinquish() { Self.claims.withLock { $0.removeValue(forKey: self) }?.unsubscribe?() }

    fileprivate static func retire(_ writer: FrameWriter) {
        let receiver = ObjectIdentifier(writer)
        claims.withLock { held in held = held.filter { $0.key.receiver != receiver } }
    }

    fileprivate func join(_ turn: UUID, through worker: ProcessRequests?) throws(WindowServerError) {
        try WindowServerError.catching {
            try Self.claims.withLock { held throws(AccessibilityError) in
                switch held[self] {
                case let claim? where claim.worker === worker: held[self]?.turns.insert(turn)
                default:
                    let unsubscribe = try worker?.onClose { _ in
                        Self.claims.withLock { claims in claims[self] = claims[self]?.first == turn ? nil : claims[self] }
                    }
                    held[self] = Claim(worker: worker, first: turn, turns: [turn], unsubscribe: unsubscribe)
                }
            }
        }
    }

    fileprivate func leave(_ turn: UUID, deferring isDeferred: Bool) -> Self? {
        let isLast = Self.claims.withLock { held in held[self]?.turns.remove(turn) != nil && held[self]?.turns.isEmpty == true }
        return isLast && !isDeferred ? self : nil
    }

    fileprivate func restore(through accessor: WindowAccess) async throws(WindowServerError) {
        do throws(WindowServerError) {
            try await accessor.perform(pid: pid, ignoringCircuit: true, call: .action) { () throws(WindowServerError) in try accessor.setEnhancedUserInterface(true, pid) }
        } catch where error.cause == .unansweredMayHaveRun || error.cause == .unanswered || error.cause == .accessibility(.init(.cannotComplete)) {
            let failure = error
            let read = await Result { () async throws(WindowServerError) in
                try await accessor.perform(pid: pid, ignoringCircuit: true) { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }
            }
            try WindowServerError.require(read == .success(true), failure.adding([read[case: \.failure]]))
        }
        relinquish()
    }
}

@MemberwiseInit(.internal) final class FrameWriter: Sendable {
    private struct Target: Hashable {
        let id: CGWindowID
        let control: Element?
    }

    private struct Batch: Sendable {
        let turn: UUID
        let policy: FrameWritePolicy
        let displays: [Display]
        let starts: [CGWindowID: CGRect]
        var accessor: WindowAccess

        func awaitsSize(of request: FrameWriteRequest, showing shown: CGRect) -> Bool {
            policy.verifiesReadBack && accessor.canResize != false && !policy.matches(shown.size, expected: request.targetFrame.size)
                && starts[request.windowID].map { start in !policy.matches(start.size, expected: request.targetFrame.size) && policy.matches(shown.size, expected: start.size) } == true
        }

        func isWideBesideDock(_ shown: CGRect, for target: CGRect) -> Bool {
            let isBeside = displays.display(holding: target).map { area in
                let (whole, usable) = (area.bounds, area.usableBounds)
                return (usable.minX > whole.minX && target.minX - usable.minX <= policy.readBackTolerance) || (usable.maxX < whole.maxX && usable.maxX - target.maxX <= policy.readBackTolerance)
            }
            return policy.verifiesReadBack && policy.dockRetryOffset > 0 && accessor.canResize != false && isBeside == true && shown.width.rounded() > target.width.rounded()
        }
    }

    @CasePathable private enum Landing: Sendable {
        case pending(CGRect, progressed: Bool)
        case settled(FrameWriteOutcome)

        var outcome: FrameWriteOutcome {
            switch self {
            case .pending(let shown, _): .failure(.readBack(.rect(shown)))
            case .settled(let outcome): outcome
            }
        }
    }

    private struct State {
        var draining: Deferred<Void, Never>?
        var turns: [UUID: Task<Void, Never>?] = [:]
        var latest: [Target: (turn: UUID, owner: WindowOwner)] = [:]

        mutating func admit(_ turn: UUID, for requests: [FrameWriteRequest], control: Element?) throws(WindowServerError) {
            try WindowServerError.require(draining == nil, .cancelled)
            latest.merge(requests.lazy.map { request in (Target(id: request.windowID, control: control), (turn: turn, owner: request.owner)) }) { _, next in next }
            turns.updateValue(nil, forKey: turn)
        }
    }

    private let state = Mutex(State())
    @Init(.internal) private let accessor: WindowAccess

    @Init(.internal, default: { await MainActor.run { NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled } }, escaping: true) private let isAssistiveTechnologyActive:
        @Sendable () async -> Bool

    @Init(.internal, default: nil) private let requireOwner: (@Sendable (CGWindowID, Int32) throws(WindowServerError) -> Void)?

    deinit { ApplicationAssistance.retire(self) }

    // --- [TURNS]

    func invalidate(windowID: CGWindowID, preserving successor: WindowOwner?) {
        state.withLock { held in held.latest = held.latest.filter { target, claim in target.id != windowID || successor?.agrees(with: claim.owner) == true } }
        accessor.processes?.invalidate(windowID)
    }

    func close() -> Deferred<Void, Never> {
        let (drained, active) = state.withLock { held in
            let drained = held.draining ?? Deferred<Void, Never>()
            held.draining = drained
            return (drained, Array(held.turns.values))
        }
        active.forEach { $0?.cancel() }
        (active.isEmpty ? drained : nil)?.resolve()
        return drained
    }

    private func retire(_ turn: UUID) {
        state.withLock { held in
            held.latest = held.latest.filter { $0.value.turn != turn }
            held.turns[turn] = nil
            return held.turns.isEmpty ? held.draining : nil
        }?.resolve()
    }

    private func requireCurrent(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(isCurrent(request, in: batch), .cancelled)
        let validate = request.ownerConnection == 0 ? nil : requireOwner
        try validate?(request.windowID, request.ownerConnection)
    }

    private func isCurrent(_ request: FrameWriteRequest, in batch: Batch) -> Bool { state.withLock { $0.latest[Target(id: request.windowID, control: batch.accessor.control)]?.turn } == batch.turn }

    private func landing(_ written: Result<Landing, WindowServerError>, of request: FrameWriteRequest, in batch: Batch) -> Landing {
        switch written {
        case _ where !isCurrent(request, in: batch): .settled(.superseded)
        case .success(let landing): landing
        case .failure(let error): .settled(.failure(error))
        }
    }

    private func failures(_ requests: [FrameWriteRequest], in batch: Batch, _ error: WindowServerError) -> [CGWindowID: Landing] {
        Dictionary(uniqueKeysWithValues: requests.map { request in (request.windowID, landing(.failure(error), of: request, in: batch)) })
    }

    // --- [BATCH]

    func write(
        _ requests: [FrameWriteRequest], from frames: [CGWindowID: CGRect] = [:], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), through accessor: WindowAccess? = nil,
        displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(), refused: FrameWriteReport = .init(), onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        let (turn, access) = (UUID(), accessor ?? self.accessor)
        let (reports, settled) = AsyncStream<FrameWriteReport>.makeStream()
        do throws(WindowServerError) {
            try WindowServerError.checkCancellation()
            let task = try state.withLock { held throws(WindowServerError) in
                try held.admit(turn, for: requests, control: access.control)
                let task = Task { [self] in
                    defer {
                        retire(turn)
                        settled.finish()
                    }
                    let needsDisplays = requests.contains { request in request.mode ?? policy.mode == .automatic || policy.verifiesReadBack && policy.dockRetryOffset > 0 }
                    let areas = await displays == nil && needsDisplays ? Display.screens() : displays ?? []
                    let batch = Batch(turn: turn, policy: policy, displays: areas, starts: frames, accessor: access)
                    await withDiscardingTaskGroup { group in
                        Dictionary(grouping: requests, by: \.pid).forEach { pid, requests in
                            group.addTask { [self] in settled.yield(await write(requests, of: pid, in: batch, motion: motion, clock: clock)) }
                        }
                    }
                }
                held.turns[turn] = task
                return task
            }
            return await withTaskCancellationHandler {
                await withTaskCancellationShield {
                    switch refused.outcomes.first {
                    case nil: ()
                    case .some: await onSettled(refused)
                    }
                    return await reports.reduce(into: refused) { all, report in
                        await onSettled(report)
                        all.outcomes.merge(report.outcomes) { _, latest in latest }
                        all.restorationFailures.merge(report.restorationFailures) { _, latest in latest }
                    }
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            let rejected = Dictionary(uniqueKeysWithValues: requests.map { ($0.windowID, FrameWriteOutcome.failure(error)) })
            let report = FrameWriteReport(outcomes: refused.outcomes.merging(rejected) { _, failure in failure }, restorationFailures: refused.restorationFailures)
            await withTaskCancellationShield { await onSettled(report) }
            return report
        }
    }

    private func write(_ requests: [FrameWriteRequest], of pid: pid_t, in shared: Batch, motion: FrameMotion, clock: some Clock<Duration>) async -> FrameWriteReport {
        var batch = shared
        do throws(WindowServerError) {
            batch.accessor = try shared.accessor.incumbent(for: pid)
            let worker = try batch.accessor.workers?(pid)
            let (replaced, owned) = requests.partitioned { request in request.expectedProcess == nil || request.expectedProcess == worker?.identity }
            let process = worker.map(ApplicationAssistance.init) ?? ApplicationAssistance(self, pid: pid)
            let isHeld = try await batch.policy.enhancedUserInterface == .kept ? false : suspend(process, through: worker, for: owned, in: batch)
            let placed = await move(owned, of: process, in: batch, motion: motion, clock: clock)
            let landed = await awaitSizes(placed, of: owned, for: process, in: batch, within: batch.policy.settlingDelays[...], clock: clock)
            let narrowed = await narrow(owned, of: process, in: batch, after: landed.mapValues(\.outcome))
            return await withTaskCancellationShield { [self, batch] in
                let observed = await reconcile(owned, of: process, in: batch, after: narrowed)
                let failure = await isHeld ? resume(process, in: batch) : nil
                return FrameWriteReport(
                    outcomes: observed.merging(failures(replaced, in: batch, .noSuchProcess).mapValues(\.outcome)) { observed, _ in observed }, restorationFailures: failure.map { [pid: $0] } ?? [:])
            }
        } catch { return FrameWriteReport(outcomes: failures(requests, in: batch, error).mapValues(\.outcome)) }
    }

    private func apply(
        _ requests: [FrameWriteRequest], of process: ApplicationAssistance, in batch: Batch, ignoringCircuit: Bool = false, call: AccessibilityCall = .action,
        _ operation: @escaping @Sendable (FrameWriteRequest) throws(WindowServerError) -> Landing
    ) async -> [CGWindowID: Landing] {
        do throws(WindowServerError) {
            return try await requests.isEmpty
                ? [:]
                : process.withLock { () async throws(WindowServerError) -> [CGWindowID: Landing] in
                    let deliveries = await Array(
                        requests.async.map { [self] request in
                            let written = await Result { () async throws(WindowServerError) -> Landing in
                                try requireCurrent(request, in: batch)
                                return try await batch.accessor.perform(pid: request.pid, ignoringCircuit: ignoringCircuit, call: call) { () throws(WindowServerError) in try operation(request) }
                            }
                            return (request.windowID, landing(written, of: request, in: batch))
                        })
                    let skipped = requests.dropFirst(deliveries.count).map { request in (request.windowID, landing(.failure(.cancelled), of: request, in: batch)) }
                    return Dictionary(uniqueKeysWithValues: chain(deliveries, skipped))
                }
        } catch { return failures(requests, in: batch, error) }
    }

    // --- [MOTION]

    private func move(_ requests: [FrameWriteRequest], of process: ApplicationAssistance, in batch: Batch, motion: FrameMotion, clock: some Clock<Duration>) async -> [CGWindowID: Landing] {
        func write(_ requests: [FrameWriteRequest], steppingFrom previous: [CGWindowID: CGRect]? = nil) async -> [CGWindowID: Landing] {
            await apply(requests, of: process, in: batch) { [self] request throws(WindowServerError) in try place(request, in: batch, steppingFrom: previous?[request.windowID]) }
        }
        let (still, moving) = requests.partitioned { request in motion != .instant && request.animates && batch.starts[request.windowID].map { start in start != request.targetFrame } == true }
        var landings = await write(still)
        var (active, previous) = (moving, batch.starts)
        var steps = (moving.isEmpty ? .instant : motion).steps(clock: clock).makeAsyncIterator()
        while !active.isEmpty, let progress = await steps.next(isolation: #isolation) {
            let written = await write(
                active.map { request in request.aimed(at: (batch.starts[request.windowID] ?? request.targetFrame).interpolated(to: request.targetFrame, at: progress)) }, steppingFrom: previous)
            previous = written.compactMapValues { $0.outcome[case: \.applied] }
            landings.merge(written.filter { previous[$0.key] == nil }) { _, latest in latest }
            active = active.filter { previous[$0.windowID] != nil }
        }
        return landings.merging(await write(active)) { _, latest in latest }
    }

    // --- [LATE_SIZES]

    private func awaitSizes(
        _ landings: [CGWindowID: Landing], of requests: [FrameWriteRequest], for process: ApplicationAssistance, in batch: Batch, within delays: ArraySlice<Duration>, clock: some Clock<Duration>
    ) async -> [CGWindowID: Landing] {
        let pending = requests.filter { request in landings[request.windowID]?.is(\.pending) == true }
        switch delays.first {
        case let delay? where !pending.isEmpty:
            let isLast = delays.count == 1
            let interruption = await WindowServerError.failure { () async throws(WindowServerError) in try await WindowServerError.catching { try await clock.sleep(for: delay) } }
            let read =
                switch interruption {
                case let error?: failures(pending, in: batch, error)
                case nil:
                    await apply(pending, of: process, in: batch) { [self] request throws(WindowServerError) in
                        let shown = try observe(request, in: batch)
                        switch landings[request.windowID] {
                        case .pending? where isLast || batch.policy.matches(shown.size, expected: request.targetFrame.size): return try .settled(.applied(settle(shown, for: request, in: batch)))
                        case .pending(_, false)? where batch.awaitsSize(of: request, showing: shown):
                            try send(.size(request.targetFrame.size), to: request, in: batch)
                            return .pending(shown, progressed: false)
                        default: return .pending(shown, progressed: true)
                        }
                    }
                }
            let latest = landings.merging(read) { previous, current in current.is(\.pending) ? current : .settled(keepingReadBack(previous.outcome, current.outcome)) }
            return await awaitSizes(latest, of: pending, for: process, in: batch, within: delays.dropFirst(), clock: clock)
        default: return landings
        }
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
        let samples = await apply(unresolved, of: process, in: batch, ignoringCircuit: true, call: .read) { [self] request throws(WindowServerError) in
            try .settled(.applied(settle(observe(request, in: batch), for: request, in: batch, repairing: false)))
        }
        return outcomes.merging(samples.mapValues(\.outcome), uniquingKeysWith: reconcile)
    }

    private func reconcile(_ previous: FrameWriteOutcome, _ current: FrameWriteOutcome) -> FrameWriteOutcome {
        switch (previous, current) {
        case (.failure(let reply), .applied) where reply.cause == .unansweredMayHaveRun: current
        case (.failure(let reply), .applied(let frame)): .failure(reply.adding([.readBack(.rect(frame))]))
        case (.failure(let reply), .failure(let read)): .failure(reply.adding([read]))
        default: current
        }
    }

    // --- [SIDE_DOCK]

    private func narrow(_ requests: [FrameWriteRequest], of process: ApplicationAssistance, in batch: Batch, after outcomes: [CGWindowID: FrameWriteOutcome]) async -> [CGWindowID: FrameWriteOutcome] {
        let wide = requests.filter { request in outcomes[request.windowID]?[case: \.failure]?.shownFrame.map { batch.isWideBesideDock($0, for: request.targetFrame) } == true }
        let replies = await apply(wide, of: process, in: batch) { [self] request throws(WindowServerError) in try .settled(.applied(place(request, asideIn: batch))) }
        return outcomes.merging(replies.mapValues(\.outcome), uniquingKeysWith: keepingReadBack)
    }

    private func place(_ request: FrameWriteRequest, asideIn batch: Batch) throws(WindowServerError) -> CGRect {
        let (target, offset) = (request.targetFrame, -batch.policy.dockRetryOffset)
        do throws(WindowServerError) { try send(.position(target.offsetBy(dx: offset, dy: offset).origin), to: request, in: batch) } catch where error.cause == .unansweredMayHaveRun {
            throw .recoveryPending([error])
        }
        let refusal = WindowServerError.failure { () throws(WindowServerError) in try send(.size(target.size), to: request, in: batch) }
        let restored = withTaskCancellationShield {
            Result { () throws(WindowServerError) -> CGRect in
                do throws(WindowServerError) {
                    try send(.position(target.origin), to: request, in: batch)
                    return try settle(observe(request, in: batch), for: request, in: batch, repairing: refusal == nil)
                } catch where error.cause.shownFrame == nil { throw .recoveryPending(error.errors) }
            }
        }
        switch (refusal, restored) {
        case (nil, _): return try restored.get()
        case (let failure?, .success(let frame)): throw failure.adding([.readBack(.rect(frame))])
        case (let failure?, .failure(let error)): throw failure.adding([error])
        }
    }

    // --- [WRITES]

    func write(_ target: CGRect, to windowID: CGWindowID, pid: pid_t, policy: FrameWritePolicy = .init()) throws(WindowServerError) -> CGRect {
        let request = FrameWriteRequest(windowID: windowID, pid: pid, targetFrame: target)
        let batch = try Batch(turn: UUID(), policy: policy, displays: [], starts: [:], accessor: accessor.incumbent(for: pid))
        try state.withLock { held throws(WindowServerError) in try held.admit(batch.turn, for: [request], control: accessor.control) }
        defer { retire(batch.turn) }
        do throws(WindowServerError) { return try WindowServerError.require(place(request, in: batch).outcome[case: \.applied], or: .unanswered) } catch
            where FrameWriteOutcome.failure(error).needsReadBack
        {
            let observation: FrameWriteOutcome = withTaskCancellationShield {
                do throws(WindowServerError) {
                    try requireCurrent(request, in: batch)
                    return try .applied(settle(observe(request, in: batch), for: request, in: batch, repairing: false))
                } catch { return .failure(error) }
            }
            return try reconcile(.failure(error), observation).result.get()
        }
    }

    private func place(_ request: FrameWriteRequest, in batch: Batch, steppingFrom previous: CGRect? = nil) throws(WindowServerError) -> Landing {
        let mode = request.mode ?? batch.policy.mode
        let current = try previous == nil && mode == .automatic ? batch.accessor.frame(request.windowID, request.pid) : previous
        let actions = mode.actions(from: current, to: request.targetFrame, in: batch.displays, tolerance: batch.policy.readBackTolerance, isLanding: previous == nil).filter { action in
            batch.accessor.canResize != false || action == .position(request.targetFrame.origin)
        }
        let refusal = actions.enumerated().firstNonNil { index, action in
            WindowServerError.failure { () throws(WindowServerError) in try send(action, to: request, in: batch) }.map { index == 0 ? $0 : .recoveryPending([$0]) }
        }
        try refusal?.raise()
        do throws(WindowServerError) { return try previous != nil || (actions.isEmpty && request.placement == nil) ? .settled(.applied(request.targetFrame)) : confirm(request, in: batch) } catch
            where !actions.isEmpty
        {
            switch error.cause {
            case .readBack, .unanswered, .unansweredMayHaveRun, .recoveryPending: throw error
            default: throw .recoveryPending(error.errors)
            }
        }
    }

    private func send(_ action: WindowAccess.Action, to request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) {
        try requireCurrent(request, in: batch)
        do throws(WindowServerError) { try batch.accessor.send(action, request.windowID, request.pid) } catch where error.cause[case: \.accessibility]?.code == .cannotComplete {
            throw .unansweredMayHaveRun
        }
    }

    // --- [ARRIVAL]

    private func observe(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) -> CGRect {
        let frame = try batch.accessor.frame(request.windowID, request.pid)
        return try WindowServerError.require(frame.flatMap { $0.isFiniteNonEmpty ? $0 : nil }, or: .unanswered)
    }

    private func confirm(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) -> Landing {
        let shown = try observe(request, in: batch)
        let isUnchanged = !batch.policy.settlingDelays.isEmpty && batch.awaitsSize(of: request, showing: shown)
        let asksWhetherItResizes = isUnchanged && request.placement != nil && batch.accessor.canResize == nil
        let canResize =
            try asksWhetherItResizes
            ? WindowServerError.catching(try batch.accessor.isSettable(.size, request.windowID, request.pid)) { (error: WindowServerError) in error.adding([.readBack(.rect(shown))]) } : true
        return try isUnchanged && canResize ? .pending(shown, progressed: false) : .settled(.applied(settle(shown, for: request, in: batch)))
    }

    private func settle(_ shown: CGRect, for request: FrameWriteRequest, in batch: Batch, repairing: Bool = true) throws(WindowServerError) -> CGRect {
        let policy = batch.policy
        switch request.placement {
        case nil:
            try WindowServerError.require(repairing && !policy.verifiesReadBack || policy.matches(shown, expected: request.targetFrame), .readBack(.rect(shown)))
            return shown
        case let placement?:
            let aligned = try WindowServerError.require(placement.frame(accepting: shown.size), or: .readBack(.rect(shown)))
            switch policy.matches(shown.origin, expected: aligned.origin) ? nil : aligned.origin {
            case nil: return shown
            case let origin?:
                try WindowServerError.require(repairing, .readBack(.rect(shown)))
                try send(.position(origin), to: request, in: batch)
                let repaired = try WindowServerError.catching(try observe(request, in: batch)) { (error: WindowServerError) in .recoveryPending(error.errors) }
                let final = try WindowServerError.require(placement.frame(accepting: repaired.size), or: .readBack(.rect(repaired)))
                try WindowServerError.require(!policy.verifiesReadBack || policy.matches(repaired.origin, expected: final.origin), .readBack(.rect(repaired)))
                return repaired
            }
        }
    }

    // --- [ENHANCED_INTERFACE]

    private func suspend(_ process: ApplicationAssistance, through worker: ProcessRequests?, for requests: [FrameWriteRequest], in batch: Batch) async throws(WindowServerError) -> Bool {
        try await process.withLock { () async throws(WindowServerError) -> Bool in
            let isEligible = await !isAssistiveTechnologyActive() && requests.contains { (try? requireCurrent($0, in: batch)) != nil }
            let isHeld = try await isEligible ? switchOff(process, through: worker, in: batch) : false
            switch batch.policy.enhancedUserInterface {
            case .disabled where isHeld:
                process.relinquish()
                return false
            default: return isHeld
            }
        }
    }

    private func switchOff(_ process: ApplicationAssistance, through worker: ProcessRequests?, in batch: Batch) async throws(WindowServerError) -> Bool {
        let (accessor, pid, isOwed) = (batch.accessor, process.pid, process.restorationPending)
        let isOn = await Result { () async throws(WindowServerError) -> Bool? in
            try await process.isSuspended ? nil : accessor.perform(pid: pid, ignoringCircuit: isOwed) { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }
        }
        switch isOn {
        case .failure(let error) where error.cause == .noSuchProcess:
            process.relinquish()
            throw error
        case .failure(let error) where !isOwed && (error.cause == .unanswered || error.cause == .notOpen || error.isAbsent): return false
        case .failure(let error): throw error
        case .success(false?) where !isOwed: return false
        case .success(let enabled):
            try process.join(batch.turn, through: worker)
            let change = enabled == true ? accessor : nil
            do throws(WindowServerError) {
                try await change?.perform(pid: pid, call: .action) { () throws(WindowServerError) in try accessor.setEnhancedUserInterface(false, pid) }
                return true
            } catch where error.cause == .unansweredMayHaveRun { return true } catch {
                process.relinquish()
                throw error
            }
        }
    }

    private func resume(_ process: ApplicationAssistance, in batch: Batch) async -> WindowServerError? {
        do throws(WindowServerError) {
            try await process.withLock { () async throws(WindowServerError) in try await process.leave(batch.turn, deferring: isAssistiveTechnologyActive())?.restore(through: batch.accessor) }
            return nil
        } catch where error.cause == .noSuchProcess {
            process.relinquish()
            return nil
        } catch { return error }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowServerError {
    fileprivate var lastFrameEvidence: Self? {
        switch cause {
        case .aggregate(let failures): failures.reversed().firstNonNil(\.lastFrameEvidence)
        case .recoveryPending(let failures): failures.reversed().firstNonNil(\.lastFrameEvidence) ?? self
        case .readBack, .unansweredMayHaveRun: cause
        default: nil
        }
    }

    fileprivate var shownFrame: CGRect? {
        switch self {
        case .readBack(.rect(let frame)?): frame
        default: nil
        }
    }
}
