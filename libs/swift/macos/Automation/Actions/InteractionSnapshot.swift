internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct InteractionSnapshot: Sendable {
    struct Pointer: Sendable {
        let location: CGPoint
        let motion: UInt32

        init?(locating: () -> CGPoint?, counting: () -> UInt32) {
            let before = counting()
            let point = locating()
            let after = counting()
            switch point {
            case let point? where before == after: (location, motion) = (point, before)
            default: return nil
            }
        }
    }

    let pointer: Pointer?
    let front: pid_t?
    let keyFocus: pid_t?
    let stack: IdentifiedArrayOf<WindowRecord>
    let windows: IdentifiedArrayOf<WindowRecord>

    private func position(of window: WindowRecord) -> Int? { stack.index(id: window.id).flatMap { stack[$0].sameOwner(as: window) ? $0 : nil } }

    func covered(in after: Self, by target: pid_t) -> [CGWindowID] {
        let foremost = stack.firstIndex { $0.ownerPID == target } ?? stack.endIndex
        let targets = after.stack.indexed().filter { _, window in window.ownerPID == target }.map { index, window in (before: position(of: window) ?? foremost, after: index, frame: window.bounds) }
        return after.stack.indexed().filter { index, window in
            window.ownerPID != target
                && position(of: window).map { prior in targets.contains { candidate in candidate.after < index && candidate.before > prior && candidate.frame.intersects(window.bounds) } } == true
        }.map { _, window in window.id }
    }

    func raises(in after: Self, by target: pid_t) -> [CGWindowID] {
        switch (front == after.front, covered(in: after, by: target).lazy.compactMap(stack.index(id:)).max()) {
        case (true, let lowest?): stack[...lowest].reversed().compactMap { original in after.stack[id: original.id].flatMap { current in original.sameOwner(as: current) ? original.id : nil } }
        default: []
        }
    }

    func broken(in after: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>) -> [ActionStep.StepOutcome.Disturbance.Invariant] {
        let moved =
            switch (aimed.flatMap { stack[id: $0] }, aimed.flatMap { after.stack[id: $0] }) {
            case (let original?, let current?): original.sameOwner(as: current) && original.bounds.size == current.bounds.size && original.bounds.origin != current.bounds.origin
            default: false
            }
        let warped =
            switch (pointer, after.pointer) {
            case (let was?, let now?): was.motion == now.motion && was.location != now.location
            case (nil, _), (_, nil): false
            }
        let behind = front != target
        let changes: [(invariant: ActionStep.StepOutcome.Disturbance.Invariant, changed: Bool)] = [
            (.pointer, warped), (.front, behind && after.front == target), (.keyFocus, keyFocus != target && after.keyFocus == target),
            (.windowOrder, behind && !covered(in: after, by: target).isEmpty), (.windowFrame, moved)
        ]
        return changes.filter { $0.changed && !granted.contains($0.invariant) }.map(\.invariant)
    }

    func disturbances(
        _ broken: [ActionStep.StepOutcome.Disturbance.Invariant], rekeyed: Bool, settling reads: some AsyncSequence<(read: Result<Self, AutomationError>, last: Bool), Never> & Sendable,
        by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>
    ) async -> (disturbances: [ActionStep.StepOutcome.Disturbance], failure: AutomationError?) {
        let outcomes = reads.compactMap { read, last -> Result<(remaining: [ActionStep.StepOutcome.Disturbance.Invariant], pointer: Pointer?), AutomationError>? in
            switch read {
            case .failure(let error): return .failure(error)
            case .success(let sample):
                let remaining = self.broken(in: sample, by: target, aimed: aimed, granted: granted)
                return last || !remaining.contains(.windowOrder) ? .success((remaining, sample.pointer)) : nil
            }
        }
        let outcome = await outcomes.first { _ in true }
        let settled = try? outcome?.get()
        let remaining = settled?.remaining ?? broken
        let restoredPointer =
            switch (pointer, settled?.pointer) {
            case (let original?, let current?): original.location == current.location
            default: false
            }
        let repairs = broken.map { invariant in ActionStep.StepOutcome.Disturbance(invariant: invariant, repaired: invariant == .pointer ? restoredPointer : !remaining.contains(invariant)) }
        return (repairs + (rekeyed ? [ActionStep.StepOutcome.Disturbance(invariant: .keyWindow, repaired: false)] : []), outcome?.failure)
    }
}

extension InteractionSnapshot {
    private static let motions: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]

    init(pointer: Pointer?, front: pid_t?, keyFocus: pid_t?, listing windows: IdentifiedArrayOf<WindowRecord>, stacked numbers: [CGWindowID]) {
        let ordered = numbers.compactMap { windows[id: $0] }
        let level = CGWindowLevelForKey(.normalWindow)
        let stack = IdentifiedArray(ordered.lazy.filter { $0.level == level }) { first, _ in first }
        self.init(pointer: pointer, front: front, keyFocus: keyFocus, stack: stack, windows: IdentifiedArray(ordered + windows) { first, _ in first })
    }

    init(on connection: ServerConnection, reading fields: WindowRecord.Fields = []) throws(AutomationError) {
        let holders = try AutomationError.catching { (front: try ProcessSerial.frontProcess(), keyFocus: try ProcessSerial.keyFocusProcess()) }
        let pointer = Pointer(
            locating: { CGEvent(source: nil)?.location }, counting: { Self.motions.reduce(0) { total, type in total &+ CGEventSource.counterForEventType(.hidSystemState, eventType: type) } })
        let windows = try AutomationError.catching { try connection.windows(reading: fields) }
        let stack = try AutomationError.catching { try ServerConnection.windowIDs(.onscreen) }
        self.init(pointer: pointer, front: holders.front, keyFocus: holders.keyFocus, listing: windows, stacked: stack)
    }

    func repairDisturbances(
        after: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>, on connection: ServerConnection, within settle: Duration,
        clock: some Clock<Duration>
    ) async -> (disturbances: [ActionStep.StepOutcome.Disturbance], failure: AutomationError?) {
        let broken = broken(in: after, by: target, aimed: aimed, granted: granted)
        return broken.isEmpty ? ([], nil) : await restoring(broken, after: after, by: target, aimed: aimed, granted: granted, on: connection, within: settle, clock: clock)
    }

    private func restoring(
        _ broken: [ActionStep.StepOutcome.Disturbance.Invariant], after: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>,
        on connection: ServerConnection, within settle: Duration, clock: some Clock<Duration>
    ) async -> (disturbances: [ActionStep.StepOutcome.Disturbance], failure: AutomationError?) {
        let raises = broken.contains(.windowOrder) ? raises(in: after, by: target) : []
        let reorders = Result { () throws(AutomationError) in
            try raises.isEmpty ? nil : AutomationError.catching { try connection.notifications(for: [.windowReordered], windows: Set(raises)) }
        }
        let notifications = reorders.success.flatMap(\.self)
        defer { notifications?.cancel() }
        let front = raises.isEmpty ? nil : after.front
        let held = await keyWindow(of: front, on: connection)
        let raised = await raise(raises, under: front, on: connection)
        let current = await keyWindow(of: raised.isMoved ? front : nil, on: connection)
        let rekeyed = raised.isMoved && held.failure == nil && current.failure == nil && current != held
        let deadline = clock.now.advanced(by: settle)
        let (signals, signal) = AsyncStream<Bool>.makeStream()
        signal.yield(raises.isEmpty)
        let reads = signals.map { @Sendable last in (read: Result { () throws(AutomationError) -> Self in try Self(on: connection) }, last: last) }
        let settled = await withDiscardingTaskGroup { group in
            group.addTask { _ = try? await notifications?.forEach { _ in signal.yield(false) } }
            group.addTask {
                _ = await Result(catching: { () async throws(any Error) in try await clock.sleep(until: deadline, tolerance: .zero) })
                signal.yield(true)
                signal.finish()
            }
            defer { group.cancelAll() }
            return await disturbances(broken, rekeyed: rekeyed, settling: reads, by: target, aimed: aimed, granted: granted)
        }
        return (settled.disturbances, AutomationError([settled.failure, reorders.failure, held.failure, current.failure] + raised.failures))
    }

    private func keyWindow(of front: pid_t?, on connection: ServerConnection) async -> Result<CGWindowID?, AutomationError> {
        await Result { () async throws(AutomationError) in
            switch front {
            case let pid?: try await AutomationError.catching { try await connection.focusedWindow(of: pid) }
            case nil: nil
            }
        }
    }

    private func raise(_ raises: [CGWindowID], under front: pid_t?, on connection: ServerConnection) async -> (isMoved: Bool, failures: [AutomationError]) {
        let request = ElementSnapshotRequest(attributes: [.windows, .focusedWindow, .mainWindow], retryingOmissions: true)
        let owners = OrderedSet(raises.compactMap { stack[id: $0]?.ownerPID }).map { pid in Result { () throws(Errno) in try ProcessInstance(of: pid) }.mapError(AutomationError.system) }
        let found = await owners.concurrentMap { owner in
            await Result { () async throws(AutomationError) -> (windows: [(CGWindowID, Element)], failures: [AutomationError]) in
                let process = try owner.get()
                let listed = try await AutomationError.catching { try await connection.accessibility.application(process).snapshot(request) }.windowCandidates
                let records = await listed.elements.concurrentMap { window in
                    await Result { () async throws(AutomationError) in try await AutomationError.catching { try await connection.window(for: window, reading: []) } }
                }
                let windows = zip(listed.elements, records).compactMap { window, record in
                    (try? record.get()).flatMap { current in stack[id: current.id]?.sameOwner(as: current) == true ? (current.id, window) : nil }
                }
                return (windows, listed.failures.map { AutomationError($0) } + records.compactMap(\.failure))
            }
        }
        let elements = Dictionary(found.compactMap { try? $0.get().windows }.joined()) { first, _ in first }
        let targets = raises.compactMap { elements[$0] }
        let outcomes = await Array(
            targets.async.map { window in
                await Result { () async throws(AutomationError) -> Bool in
                    switch try ProcessSerial.frontPID {
                    case front:
                        try await AutomationError.catching { try await window.raise() }
                        return true
                    default: return false
                    }
                }
            })
        let failures = found.flatMap { entry in entry.failure.map { [$0] } ?? (try? entry.get().failures) ?? [] }
        return (outcomes.contains(.success(true)), failures + outcomes.compactMap(\.failure))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<ActionStep.StepOutcome.Disturbance.Invariant> {
    static var foreground: Self { [.front, .keyFocus, .windowOrder] }
    static var opening: Self { [.keyFocus] }
}
