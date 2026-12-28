internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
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
            case let point? where before == after:
                location = point
                motion = before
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
    ) async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let outcomes = reads.compactMap { read, last -> Result<(remaining: [ActionStep.StepOutcome.Disturbance.Invariant], pointer: Pointer?), AutomationError>? in
            switch read {
            case .failure(let error): return .failure(error)
            case .success(let sample):
                let remaining = self.broken(in: sample, by: target, aimed: aimed, granted: granted)
                return last || !remaining.contains(.windowOrder) ? .success((remaining, sample.pointer)) : nil
            }
        }
        let outcome = await outcomes.first { _ in true }
        let settled = try outcome?.get()
        let remaining = settled?.remaining ?? broken
        let restoredPointer =
            switch (pointer, settled?.pointer) {
            case (let original?, let current?): original.location == current.location
            default: false
            }
        return broken.map { invariant in ActionStep.StepOutcome.Disturbance(invariant: invariant, repaired: invariant == .pointer ? restoredPointer : !remaining.contains(invariant)) }
            + (rekeyed ? [ActionStep.StepOutcome.Disturbance(invariant: .keyWindow, repaired: false)] : [])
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
        self.init(pointer: pointer, front: holders.front, keyFocus: holders.keyFocus, listing: windows, stacked: ServerConnection.stackedWindowIDs)
    }

    func repairDisturbances(
        after: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>, on connection: ServerConnection, within settle: Duration,
        clock: some Clock<Duration>
    ) async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let broken = broken(in: after, by: target, aimed: aimed, granted: granted)
        return broken.isEmpty ? [] : try await restoring(broken, after: after, by: target, aimed: aimed, granted: granted, on: connection, within: settle, clock: clock)
    }

    private func restoring(
        _ broken: [ActionStep.StepOutcome.Disturbance.Invariant], after: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>,
        on connection: ServerConnection, within settle: Duration, clock: some Clock<Duration>
    ) async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let raises: [CGWindowID] =
            switch broken.contains(.windowOrder) {
            case true: raises(in: after, by: target)
            case false: []
            }
        let watched = Set(raises)
        let reorders = watched.isEmpty ? nil : try? connection.notifications(for: [.windowReordered], windows: watched)
        defer { reorders?.cancel() }
        let holders = Set(raises.compactMap { stack[id: $0]?.ownerPID })
        let front = raises.isEmpty ? nil : after.front
        let accessibility = connection.accessibility
        let windows = await holders.concurrentMap { pid in
            let candidates = (try? await accessibility.application(pid: pid).windows()) ?? []
            return await candidates.concurrentMap { window -> (CGWindowID, Element)? in
                let record = try? await connection.window(for: window, reading: [])
                return record.flatMap { current in stack[id: current.id]?.sameOwner(as: current) == true ? (current.id, window) : nil }
            }.compactMap(\.self)
        }
        let elements = Dictionary(windows.joined()) { first, _ in first }
        let held: CGWindowID? =
            switch front {
            case let pid?: try? await connection.focusedWindow(of: pid)
            case nil: nil
            }
        let raised = await Array(raises.async.compactMap { elements[$0] }.map { window in (try? await window.raise()) != nil }).contains(true)
        let rekeyed =
            switch (raised, front) {
            case (true, let front?): (try? await connection.focusedWindow(of: front)) != held
            case (false, _), (true, nil): false
            }
        let deadline = clock.now.advanced(by: settle)
        let (signals, signal) = AsyncStream<Bool>.makeStream()
        signal.yield(watched.isEmpty)
        let reads = signals.map { @Sendable last in (read: Result { () throws(AutomationError) -> Self in try Self(on: connection) }, last: last) }
        return try await withDiscardingTaskGroup { group in
            group.addTask { _ = try? await reorders?.forEach { _ in signal.yield(false) } }
            group.addTask {
                _ = await Result(catching: { () async throws(any Error) in try await clock.sleep(until: deadline, tolerance: .zero) })
                signal.yield(true)
                signal.finish()
            }
            defer { group.cancelAll() }
            return await Result { () async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] in
                try await disturbances(broken, rekeyed: rekeyed, settling: reads, by: target, aimed: aimed, granted: granted)
            }
        }.get()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<ActionStep.StepOutcome.Disturbance.Invariant> {
    static var foreground: Self { [.front, .keyFocus, .windowOrder] }
    static var opening: Self { [.keyFocus] }
}
