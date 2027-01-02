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
internal import Interface
internal import MemberwiseInit
public import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameWriteMode: String, Codable, Hashable, Sendable {
    case automatic
    case positionThenSize
    case sizeThenPosition
    case sizePositionSize

    fileprivate func actions(from current: CGRect?, to target: CGRect, in displays: [Display], tolerance: CGPoint, isLanding: Bool, canResize: Bool?) -> [WindowAccess.Action] {
        let (move, resize) = (WindowAccess.Action.position(target.origin), WindowAccess.Action.size(target.size))
        let excess = { (rect: CGRect, bounds: CGRect) -> CGFloat in
            max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX) + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
        }
        func balance(_ frame: CGRect) -> CGFloat? {
            displays.display(holding: frame).flatMap { area in
                area.bounds.contains(target) && area.usableBounds.insetBy(dx: -tolerance.x, dy: -tolerance.y).contains(frame)
                    ? excess(CGRect(origin: target.origin, size: frame.size), area.usableBounds) - excess(CGRect(origin: frame.origin, size: target.size), area.usableBounds) : nil
            }
        }
        return switch (self, current) {
        case _ where canResize == false: self == .automatic && current?.origin == target.origin ? [] : [move]
        case (.positionThenSize, _): [move, resize]
        case (.sizeThenPosition, _): [resize, move]
        case (.sizePositionSize, _): [resize, move, resize]
        case (.automatic, target?): []
        case (.automatic, let frame?) where frame.origin == target.origin: [resize]
        case (.automatic, let frame?) where frame.size == target.size: [move]
        case (.automatic, _):
            switch current.flatMap(balance) ?? .zero {
            case ..<(-max(tolerance.x, tolerance.y)): [move, resize]
            case ...max(tolerance.x, tolerance.y) where isLanding: [resize, move, resize]
            case _: [resize, move]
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

    consuming func validated() throws(WindowServerError) -> Self {
        try WindowServerError.require(targetFrame.isFiniteNonEmpty && targetFrame.size.isPositiveFinite, .invalidValue(.rect(targetFrame)))
        return self
    }

    consuming func aimed(at frame: CGRect) -> Self {
        targetFrame = frame
        return self
    }
}

@CasePathable @dynamicMemberLookup public enum FrameWriteOutcome: Equatable, Sendable {
    case applied(CGRect)
    case superseded
    case failure(WindowServerError)

    public var observedFrame: CGRect? { self[case: \.applied] ?? self[case: \.failure]?.lastFrameEvidence?.shownFrame }

    var result: Result<CGRect, WindowServerError> {
        switch self {
        case .applied(let frame): .success(frame)
        case .failure(let error): .failure(error)
        case .superseded: .failure(.cancelled)
        }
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
    public var tolerance: CGRect = CGRect(x: 2, y: 2, width: 2, height: 2)
    public var settlingDelays: [Duration] = []
    public var dockRetryOffset: CGFloat = 4

    public func matches(_ observed: CGRect, expected: CGRect) -> Bool {
        observed.isFiniteNonEmpty && expected.isFiniteNonEmpty && matches(observed.origin, expected: expected.origin) && matches(observed.size, expected: expected.size)
    }

    func matches(_ observed: CGPoint, expected: CGPoint) -> Bool { abs(observed.x - expected.x) <= tolerance.origin.x && abs(observed.y - expected.y) <= tolerance.origin.y }

    func matches(_ observed: CGSize, expected: CGSize) -> Bool { abs(observed.width - expected.width) <= tolerance.size.width && abs(observed.height - expected.height) <= tolerance.size.height }
}

package struct EnhancedUserInterfaceSession: Hashable, Sendable {
    private struct Claim: Sendable {
        weak var worker: ProcessRequests?
        let first: UUID
        var turns: Set<UUID>
        let unsubscribe: (@Sendable () -> Void)?
    }

    private static let changes = AsyncLock(keyedBy: EnhancedUserInterfaceSession.self)
    private static let claims = Mutex<[EnhancedUserInterfaceSession: Claim]>([:])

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

    fileprivate func join(_ revision: UUID, through worker: ProcessRequests?) throws(WindowServerError) {
        try WindowServerError.catching {
            try Self.claims.withLock { held throws(AccessibilityError) in
                switch held[self] {
                case let claim? where claim.worker === worker: held[self]?.turns.insert(revision)
                case .some, nil:
                    let unsubscribe = try worker?.onClose { _ in Self.claims.withLock { claims in claims[self] = claims[self]?.first == revision ? nil : claims[self] } }
                    held[self] = Claim(worker: worker, first: revision, turns: [revision], unsubscribe: unsubscribe)
                }
            }
        }
    }

    fileprivate func leave(_ revision: UUID, deferring isDeferred: Bool) -> Self? {
        let isLast = Self.claims.withLock { held in held[self]?.turns.remove(revision) != nil && held[self]?.turns.isEmpty == true }
        return isLast && !isDeferred ? self : nil
    }

    fileprivate func restore(through accessor: WindowAccess) async throws(WindowServerError) {
        do throws(WindowServerError) {
            try await accessor.perform(pid: pid, ignoringCircuit: true, call: .action) { () throws(WindowServerError) in try accessor.setEnhancedUserInterface(true, pid) }
        } catch where [.unansweredMayHaveRun, .unanswered, .accessibility(.init(.cannotComplete))].contains(error) {
            let failure = error
            let read = await Result { () async throws(WindowServerError) in
                try await accessor.perform(pid: pid, ignoringCircuit: true) { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }
            }
            try WindowServerError.require(read == .success(true), failure.adding([read.failure]))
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
        let revision: UUID
        let policy: FrameWritePolicy
        let displays: [Display]
        let starts: [CGWindowID: CGRect]
        var accessor: WindowAccess

        func awaitsSize(of request: FrameWriteRequest, showing shown: CGRect) -> Bool {
            policy.verifiesReadBack && accessor.canResize != false && !policy.matches(shown.size, expected: request.targetFrame.size)
                && starts[request.windowID].map { start in !policy.matches(start.size, expected: request.targetFrame.size) && policy.matches(shown.size, expected: start.size) } == true
        }

        func displacement(of shown: CGRect, from target: CGRect) -> CGVector? {
            displays.display(holding: target).flatMap { display in
                let whole = display.bounds
                let usable = display.usableBounds
                let edges = Direction.allCases.filter { edge in
                    let length = edge.axis.length
                    let tolerance = policy.tolerance.origin[keyPath: edge.axis.coordinate]
                    let side = edge.distance(from: .zero, to: usable)
                    return policy.verifiesReadBack && accessor.canResize != false && shown.size[keyPath: length].rounded() > target.size[keyPath: length].rounded()
                        && side < edge.distance(from: .zero, to: whole) && side - edge.distance(from: .zero, to: target) <= tolerance
                }
                let offset = edges.reduce(into: CGVector.zero) { result, edge in result[keyPath: edge.axis.delta] = edge.opposite.displacement(policy.dockRetryOffset)[keyPath: edge.axis.delta] }
                return policy.dockRetryOffset > 0 && offset != .zero ? offset : nil
            }
        }
    }

    @CasePathable fileprivate enum Landing: Sendable {
        case pending(CGRect, progressed: Bool)
        case settled(FrameWriteOutcome)

        var outcome: FrameWriteOutcome {
            switch self {
            case .pending(let shown, _): .failure(.readBack(.rect(shown)))
            case .settled(let outcome): outcome
            }
        }

        var isPending: Bool { self.is(\.pending) }
    }

    private struct State {
        var draining: Deferred<Void, Never>?
        var turns: [UUID: Task<Void, Never>?] = [:]
        var latest: [Target: (revision: UUID, owner: WindowOwner)] = [:]

        mutating func admit(_ revision: UUID, for requests: [FrameWriteRequest], control: Element?) throws(WindowServerError) {
            try WindowServerError.require(draining == nil, .cancelled)
            latest.merge(requests.lazy.map { request in (Target(id: request.windowID, control: control), (revision: revision, owner: request.owner)) }) { _, next in next }
            turns.updateValue(nil, forKey: revision)
        }
    }

    private let state = Mutex(State())
    @Init(.internal) private let accessor: WindowAccess

    @Init(.internal, default: { await MainActor.run { NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled } }, escaping: true) private let isAssistiveTechnologyActive:
        @Sendable () async -> Bool

    @Init(.internal, default: nil) private let requireOwner: (@Sendable (CGWindowID, Int32) throws(WindowServerError) -> Void)?

    deinit { EnhancedUserInterfaceSession.retire(self) }

    // --- [TURNS]

    func invalidate(windowID: CGWindowID, preserving successor: WindowOwner?) {
        state.withLock { held in held.latest = held.latest.filter { target, claim in target.id != windowID || successor?.agrees(with: claim.owner) == true } }
        accessor.processes?.invalidate(windowID)
    }

    func close() -> Deferred<Void, Never> {
        let (drained, active, idle) = state.withLock { held in
            let drained = held.draining ?? Deferred<Void, Never>()
            held.draining = drained
            return (drained, held.turns.values, held.turns.isEmpty ? drained : nil)
        }
        active.forEach { $0?.cancel() }
        idle?.resolve()
        return drained
    }

    private func retire(_ revision: UUID) {
        state.withLock { held in
            held.latest = held.latest.filter { $0.value.revision != revision }
            held.turns[revision] = nil
            return held.turns.isEmpty ? held.draining : nil
        }?.resolve()
    }

    private func requireCurrent(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(isCurrent(request, in: batch), .cancelled)
        try requireOwner?(request.windowID, request.ownerConnection)
    }

    private func isCurrent(_ request: FrameWriteRequest, in batch: Batch) -> Bool {
        state.withLock { held in held.latest[Target(id: request.windowID, control: batch.accessor.control)]?.revision } == batch.revision
    }

    private func failures(_ requests: some Sequence<FrameWriteRequest>, in batch: Batch, _ error: WindowServerError) -> some Sequence<(CGWindowID, Landing)> {
        requests.lazy.map { [self] request in (request.windowID, Landing.settled(isCurrent(request, in: batch) ? .failure(error) : .superseded)) }
    }

    // --- [BATCH]

    func write(
        _ requests: [FrameWriteRequest], from frames: [CGWindowID: CGRect] = [:], motion: FrameMotion = .instant, policy: FrameWritePolicy = .init(), through accessor: WindowAccess? = nil,
        displays: [Display]? = nil, clock: some Clock<Duration> = ContinuousClock(), refused: FrameWriteReport = .init(), onSettled: (FrameWriteReport) async -> Void = { _ in }
    ) async -> FrameWriteReport {
        do throws(WindowServerError) {
            try WindowServerError.checkCancellation()
            let (revision, access) = (UUID(), accessor ?? self.accessor)
            let (reports, settled) = AsyncStream<FrameWriteReport>.makeStream()
            let task = try state.withLock { held throws(WindowServerError) in
                try held.admit(revision, for: requests, control: access.control)
                let task = Task { [self] in
                    defer {
                        retire(revision)
                        settled.finish()
                    }
                    let retriesBesideDock = policy.verifiesReadBack && policy.dockRetryOffset > 0
                    let needsDisplays = displays == nil && requests.contains { request in retriesBesideDock || request.mode ?? policy.mode == .automatic }
                    let areas = await needsDisplays ? Display.screens() : displays ?? []
                    let batch = Batch(revision: revision, policy: policy, displays: areas, starts: frames, accessor: access)
                    let groups = Dictionary(grouping: requests, by: \.pid)
                    await groups.concurrentForEach(maxConcurrent: groups.count) { group in settled.yield(await self.write(group.value, of: group.key, in: batch, motion: motion, clock: clock)) }
                }
                held.turns[revision] = task
                return task
            }
            return await withTaskCancellationHandler {
                await withTaskCancellationShield {
                    let initial = refused.outcomes.isEmpty ? [] : [refused]
                    var all = FrameWriteReport(restorationFailures: refused.restorationFailures)
                    await chain(initial.async, reports).forEach { report in
                        await onSettled(report)
                        all.outcomes.merge(report.outcomes) { _, latest in latest }
                        all.restorationFailures.merge(report.restorationFailures) { _, latest in latest }
                    }
                    return all
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            let rejected = requests.lazy.map { ($0.windowID, FrameWriteOutcome.failure(error)) }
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
            let process = worker.map(EnhancedUserInterfaceSession.init) ?? EnhancedUserInterfaceSession(self, pid: pid)
            let isHeld = try await owned.isEmpty || batch.policy.enhancedUserInterface == .kept ? false : suspend(process, through: worker, for: owned, in: batch)
            var landings: [CGWindowID: Landing] = await move(owned, of: process, in: batch, motion: motion, clock: clock)
            let offsets = Dictionary(
                uniqueKeysWithValues: owned.compactMap { request -> (CGWindowID, CGVector)? in
                    let shown = landings[request.windowID]?.outcome.failure?.shownFrame
                    return shown.flatMap { frame in batch.displacement(of: frame, from: request.targetFrame) }.map { offset in (request.windowID, offset) }
                })
            let narrowed = await apply(owned.filter { offsets[$0.windowID] != nil }, of: process, in: batch) { [self, batch] request throws(WindowServerError) in
                let offset = try WindowServerError.require(offsets[request.windowID], or: .absent)
                return try .settled(.applied(place(request, offset: offset, asideIn: batch)))
            }
            landings.merge(narrowed, uniquingKeysWith: keepingReadBack)
            return await withTaskCancellationShield { [self, batch] in
                let unresolved = owned.filter { request in
                    let failure = landings[request.windowID]?.outcome.failure
                    return failure?.needsReadBack == true
                }
                let samples = await apply(unresolved, of: process, in: batch, call: .read) { [self] request throws(WindowServerError) in
                    try .settled(.applied(settle(observe(request, in: batch), for: request, in: batch, repairing: false)))
                }
                landings.merge(samples) { write, read in .settled(reconcile(write.outcome, read.outcome)) }
                let failure = await isHeld ? resume(process, in: batch) : nil
                landings.merge(failures(replaced, in: batch, .noSuchProcess)) { observed, _ in observed }
                return FrameWriteReport(outcomes: landings.mapValues(\.outcome), restorationFailures: failure.map { [pid: $0] } ?? [:])
            }
        } catch { return FrameWriteReport(outcomes: Dictionary(uniqueKeysWithValues: failures(requests, in: batch, error).lazy.map { window, landing in (window, landing.outcome) })) }
    }

    private func apply(
        _ requests: [FrameWriteRequest], of process: EnhancedUserInterfaceSession, in batch: Batch, call: AccessibilityCall = .action,
        _ operation: @escaping @Sendable (FrameWriteRequest) throws(WindowServerError) -> Landing
    ) async -> [CGWindowID: Landing] {
        do throws(WindowServerError) {
            return try await requests.isEmpty
                ? [:]
                : process.withLock { () async throws(WindowServerError) -> [CGWindowID: Landing] in
                    let writes = requests.async.map { request -> (CGWindowID, Landing) in
                        let written = await Result(catching: { () async throws(WindowServerError) -> Landing in
                            try self.requireCurrent(request, in: batch)
                            return try await batch.accessor.perform(pid: request.pid, ignoringCircuit: call == .read, call: call) { () throws(WindowServerError) in try operation(request) }
                        })
                        switch written {
                        case _ where !self.isCurrent(request, in: batch): return (request.windowID, .settled(.superseded))
                        case .success(let reply): return (request.windowID, reply)
                        case .failure(let error): return (request.windowID, .settled(.failure(error)))
                        }
                    }
                    let deliveries = await Dictionary(writes) { @Sendable _, latest in latest }
                    return deliveries.merging(failures(requests.dropFirst(deliveries.count), in: batch, .cancelled)) { delivered, _ in delivered }
                }
        } catch { return Dictionary(uniqueKeysWithValues: failures(requests, in: batch, error)) }
    }

    // --- [MOTION]

    private func move(_ requests: [FrameWriteRequest], of process: EnhancedUserInterfaceSession, in batch: Batch, motion: FrameMotion, clock: some Clock<Duration>) async -> [CGWindowID: Landing] {
        func write(_ requests: [FrameWriteRequest]) async -> [CGWindowID: Landing] {
            await apply(requests, of: process, in: batch) { [self] request throws(WindowServerError) in try place(request, in: batch) }
        }
        let (still, moving): ([FrameWriteRequest], [FrameWriteRequest]) = requests.partitioned { request -> Bool in
            let start = batch.starts[request.windowID]
            return motion != .instant && request.animates && start != nil && start != request.targetFrame
        }
        var landings: [CGWindowID: Landing] = await write(still)
        var active = moving
        let display = moving.first.flatMap { request in batch.displays.display(holding: request.targetFrame)?.id }
        var steps = (moving.isEmpty ? FrameMotion.instant : motion).steps(on: display, clock: clock).makeAsyncIterator()
        while !active.isEmpty, let progress = await steps.next(isolation: #isolation) {
            let written: [CGWindowID: Landing] = await apply(active, of: process, in: batch) { [self, landings] request throws(WindowServerError) in
                let start = batch.starts[request.windowID] ?? request.targetFrame
                let frame = start.interpolated(to: request.targetFrame, at: progress)
                let previous = landings[request.windowID]?.outcome.applied ?? start
                return try place(request.aimed(at: frame), in: batch, steppingFrom: previous)
            }
            landings.merge(written) { _, latest in latest }
            let landed = written.filter { _, landing in landing.outcome.applied != nil }
            active.removeAll { request in landed[request.windowID] == nil }
        }
        landings.merge(await write(active)) { _, latest in latest }
        let delays = batch.policy.settlingDelays
        let unsettled = landings.filter { _, landing in landing.isPending }
        var pending = requests.filter { request in unsettled[request.windowID] != nil }
        do throws(WindowServerError) {
            for (index, delay) in delays.enumerated() where !pending.isEmpty {
                try await WindowServerError.catching { try await clock.sleep(for: delay) }
                let read = await apply(pending, of: process, in: batch) { [self, landings, isLast = index == delays.indices.last] request throws(WindowServerError) in
                    let shown = try observe(request, in: batch)
                    switch landings[request.windowID] {
                    case .pending? where isLast || batch.policy.matches(shown.size, expected: request.targetFrame.size): return try .settled(.applied(settle(shown, for: request, in: batch)))
                    case .pending(_, false)? where batch.awaitsSize(of: request, showing: shown):
                        try send(.size(request.targetFrame.size), to: request, in: batch)
                        return .pending(shown, progressed: false)
                    default: return .pending(shown, progressed: true)
                    }
                }
                landings.merge(read, uniquingKeysWith: keepingReadBack)
                let waiting = read.filter { _, landing in landing.isPending }
                pending.removeAll { request in waiting[request.windowID] == nil }
            }
        } catch { landings.merge(failures(pending, in: batch, error), uniquingKeysWith: keepingReadBack) }
        return landings
    }

    private func keepingReadBack(_ previous: Landing, _ current: Landing) -> Landing {
        switch current {
        case .settled(.failure(let error)) where !error.needsReadBack && error.lastFrameEvidence?.shownFrame == nil:
            previous.outcome.observedFrame.map { .settled(.failure(error.adding([.readBack(.rect($0))]))) } ?? current
        case .settled, .pending: current
        }
    }

    private func reconcile(_ previous: FrameWriteOutcome, _ current: FrameWriteOutcome) -> FrameWriteOutcome {
        switch (previous, current) {
        case (.failure(.unansweredMayHaveRun), .applied), (.failure, .superseded), (.applied, _), (.superseded, _): current
        case (.failure(let reply), .applied(let frame)): .failure(reply.adding([.readBack(.rect(frame))]))
        case (.failure(let reply), .failure(let read)): .failure(reply.adding([read]))
        }
    }

    // --- [RESERVED_EDGES]

    private func place(_ request: FrameWriteRequest, offset: CGVector, asideIn batch: Batch) throws(WindowServerError) -> CGRect {
        let target = request.targetFrame
        do throws(WindowServerError) { try send(.position(target.offsetBy(dx: offset.dx, dy: offset.dy).origin), to: request, in: batch) } catch where error == .unansweredMayHaveRun {
            throw .recoveryPending([error])
        }
        let refusal = WindowServerError.failure { () throws(WindowServerError) in try send(.size(target.size), to: request, in: batch) }
        let restored = try withTaskCancellationShield { () throws(WindowServerError) -> CGRect in
            do throws(WindowServerError) {
                try send(.position(target.origin), to: request, in: batch)
                return try settle(observe(request, in: batch), for: request, in: batch, repairing: refusal == nil)
            } catch {
                let failure: WindowServerError = error.shownFrame == nil ? .recoveryPending(error.errors) : error
                throw refusal?.adding([failure]) ?? failure
            }
        }
        try refusal?.adding([.readBack(.rect(restored))]).raise()
        return restored
    }

    // --- [WRITES]

    func write(_ target: CGRect, to windowID: CGWindowID, pid: pid_t, policy: FrameWritePolicy = .init()) throws(WindowServerError) -> CGRect {
        let request = FrameWriteRequest(windowID: windowID, pid: pid, targetFrame: target)
        let batch = try Batch(revision: UUID(), policy: policy, displays: [], starts: [:], accessor: accessor.incumbent(for: pid))
        try state.withLock { held throws(WindowServerError) in try held.admit(batch.revision, for: [request], control: accessor.control) }
        defer { retire(batch.revision) }
        do throws(WindowServerError) { return try place(request, in: batch).outcome.result.get() } catch where error.needsReadBack {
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
        let actions = mode.actions(
            from: current, to: request.targetFrame, in: batch.displays, tolerance: batch.policy.tolerance.origin, isLanding: previous == nil, canResize: batch.accessor.canResize)
        let submitted = try actions.folded(from: false) { submitted, action throws(WindowServerError) in
            try WindowServerError.catching(try send(action, to: request, in: batch)) { (error: WindowServerError) in submitted ? .recoveryPending([error]) : error }
            return true
        }
        do throws(WindowServerError) { return try previous != nil || (!submitted && request.placement == nil) ? .settled(.applied(request.targetFrame)) : confirm(request, in: batch) } catch
            where submitted && !error.isAmbiguous
        { throw .recoveryPending(error.errors) }
    }

    private func send(_ action: WindowAccess.Action, to request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) {
        try requireCurrent(request, in: batch)
        do throws(WindowServerError) { try batch.accessor.send(action, request.windowID, request.pid) } catch where error == .accessibility(.init(.cannotComplete)) { throw .unansweredMayHaveRun }
    }

    // --- [ARRIVAL]

    private func observe(_ request: FrameWriteRequest, in batch: Batch) throws(WindowServerError) -> CGRect {
        let frame = try batch.accessor.frame(request.windowID, request.pid)
        return try WindowServerError.require(frame?.finiteNonEmpty, or: .unanswered)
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
        switch (request.placement, request.placement?.frame(accepting: shown.size)) {
        case (nil, _):
            try WindowServerError.require(repairing && !policy.verifiesReadBack || policy.matches(shown, expected: request.targetFrame), .readBack(.rect(shown)))
            return shown
        case (.some, nil): throw .readBack(.rect(shown))
        case (.some, let aligned?) where policy.matches(shown.origin, expected: aligned.origin): return shown
        case (let placement?, let aligned?):
            try WindowServerError.require(repairing, .readBack(.rect(shown)))
            try send(.position(aligned.origin), to: request, in: batch)
            let repaired = try WindowServerError.catching(try observe(request, in: batch)) { (error: WindowServerError) in .recoveryPending(error.errors) }
            let final = try WindowServerError.require(placement.frame(accepting: repaired.size), or: .readBack(.rect(repaired)))
            try WindowServerError.require(!policy.verifiesReadBack || policy.matches(repaired.origin, expected: final.origin), .readBack(.rect(repaired)))
            return repaired
        }
    }

    // --- [ENHANCED_INTERFACE]

    private func suspend(_ process: EnhancedUserInterfaceSession, through worker: ProcessRequests?, for requests: [FrameWriteRequest], in batch: Batch) async throws(WindowServerError) -> Bool {
        try await process.withLock { () async throws(WindowServerError) -> Bool in
            let isEligible = await !isAssistiveTechnologyActive() && requests.contains { (try? requireCurrent($0, in: batch)) != nil }
            let isHeld = try await isEligible ? switchOff(process, through: worker, in: batch) : false
            switch batch.policy.enhancedUserInterface {
            case .disabled where isHeld:
                process.relinquish()
                return false
            case .kept, .suspended, .disabled: return isHeld
            }
        }
    }

    private func switchOff(_ process: EnhancedUserInterfaceSession, through worker: ProcessRequests?, in batch: Batch) async throws(WindowServerError) -> Bool {
        let (accessor, pid, isOwed) = (batch.accessor, process.pid, process.restorationPending)
        let isOn = await Result { () async throws(WindowServerError) -> Bool? in
            try await process.isSuspended ? nil : accessor.perform(pid: pid, ignoringCircuit: isOwed) { () throws(WindowServerError) in try accessor.enhancedUserInterface(pid) }
        }
        switch isOn {
        case .failure(.noSuchProcess):
            process.relinquish()
            throw .noSuchProcess
        case .failure(let error) where !isOwed && (error == .unanswered || error == .notOpen || error.isAbsent): return false
        case .failure(let error): throw error
        case .success(false?) where !isOwed: return false
        case .success(false?), .success(nil):
            try process.join(batch.revision, through: worker)
            return true
        case .success(true?):
            try process.join(batch.revision, through: worker)
            do throws(WindowServerError) {
                try await accessor.perform(pid: pid, call: .action) { () throws(WindowServerError) in try accessor.setEnhancedUserInterface(false, pid) }
                return true
            } catch where error == .unansweredMayHaveRun { return true } catch {
                process.relinquish()
                throw error
            }
        }
    }

    private func resume(_ process: EnhancedUserInterfaceSession, in batch: Batch) async -> WindowServerError? {
        do throws(WindowServerError) {
            try await process.withLock { () async throws(WindowServerError) in try await process.leave(batch.revision, deferring: isAssistiveTechnologyActive())?.restore(through: batch.accessor) }
            return nil
        } catch where error == .noSuchProcess {
            process.relinquish()
            return nil
        } catch { return error }
    }
}
