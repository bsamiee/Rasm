internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct Standing: Sendable {
    let pointer: CGPoint?
    let motion: UInt32
    let front: pid_t?
    let keyFocus: pid_t?
    let stack: [WindowRecord]

    // --- [QUERIES]

    func covered(in after: Self, by target: pid_t) -> [CGWindowID] {
        let stood: [CGWindowID: Int] = Dictionary(stack.indexed().map { rank, window in (window.id, rank) }) { first, _ in first }
        let reach = stack.firstIndex { window in window.ownerPID == target } ?? stack.endIndex
        let risen = after.stack.indexed().filter { _, window in window.ownerPID == target }
        return after.stack.indexed().filter { rank, window in
            window.ownerPID != target
                && stood[window.id].map { before in
                    risen.contains { above, riser in above < rank && riser.bounds.intersects(window.bounds) && (stood[riser.id] ?? reach) > before }
                } == true
        }.map { _, window in window.id }
    }

    func raises(in after: Self, by target: pid_t) -> [CGWindowID] {
        let covered = Set(covered(in: after, by: target))
        let present = Set(after.stack.map(\.id))
        return switch (front == after.front, stack.lastIndex { window in covered.contains(window.id) }) {
        case (true, let lowest?): stack[...lowest].map(\.id).filter(present.contains).reversed()
        case (false, _), (true, nil): []
        }
    }

    func broken(in after: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>) -> [ActionStep.StepOutcome.Disturbance.Invariant] {
        let frame = { (standing: Self) in aimed.flatMap { number in standing.stack.first { window in window.id == number }?.bounds } }
        let moved = frame(self).flatMap { was in frame(after).map { now in was.origin != now.origin && was.size == now.size } } == true
        let warped = motion == after.motion && pointer.flatMap { was in after.pointer.map { now in was != now } } == true
        let behind = front != target
        let found: [ActionStep.StepOutcome.Disturbance.Invariant?] = [
            warped ? .pointer : nil, behind && after.front == target ? .front : nil, keyFocus != target && after.keyFocus == target ? .keyFocus : nil,
            behind && !covered(in: after, by: target).isEmpty ? .windowOrder : nil, moved ? .windowFrame : nil
        ]
        return found.compactMap(\.self).filter { invariant in !granted.contains(invariant) }
    }

    func disturbances(
        _ broken: [ActionStep.StepOutcome.Disturbance.Invariant], rekeyed: Bool, settling reads: some AsyncSequence<(read: Result<Self, AutomationError>, last: Bool), Never> & Sendable,
        by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>
    ) async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let left = { (read: Self) in Set(self.broken(in: read, by: target, aimed: aimed, granted: granted)) }
        let remaining =
            try await reads.first { read, last in last || read[case: \.success].map { standing in !left(standing).contains(.windowOrder) } != false }.map { read, _ throws(AutomationError) in
                try left(read.get())
            } ?? Set(broken)
        return broken.map { invariant in ActionStep.StepOutcome.Disturbance(invariant: invariant, repaired: !remaining.contains(invariant)) }
            + (rekeyed ? [ActionStep.StepOutcome.Disturbance(invariant: .keyWindow, repaired: false)] : [])
    }
}

extension Set<ActionStep.StepOutcome.Disturbance.Invariant> {
    /// What a step holding foreground consent may take: the front application, key focus, and the order of the windows it brings forward.
    static var foreground: Self { [.front, .keyFocus, .windowOrder] }
    /// What a step that opens a menu or popover of its target takes as its purpose: key focus moves to the opened container.
    static var opening: Self { [.keyFocus] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Standing {
    private static let motions: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]

    init() throws(AutomationError) {
        let holders = try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in
            (front: try ProcessSerial.frontProcess(), keyFocus: try ProcessSerial.keyFocusProcess())
        }
        let level = CGWindowLevelForKey(.normalWindow)
        self.init(
            pointer: CGEvent(source: nil)?.location,
            motion: Self.motions.map { type in CGEventSource.counterForEventType(.hidSystemState, eventType: type) }.reduce(0) { total, count in total &+ count }, front: holders.front,
            keyFocus: holders.keyFocus, stack: ServerConnection.stackedWindows.filter { record in record.level == level })
    }

    func repaired(
        to landed: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>, on connection: ServerConnection, within settle: Duration,
        clock: some Clock<Duration>
    ) async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let broken = broken(in: landed, by: target, aimed: aimed, granted: granted)
        return broken.isEmpty ? [] : try await restoring(broken, to: landed, by: target, aimed: aimed, granted: granted, on: connection, within: settle, clock: clock)
    }

    private func restoring(
        _ broken: [ActionStep.StepOutcome.Disturbance.Invariant], to landed: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>,
        on connection: ServerConnection, within settle: Duration, clock: some Clock<Duration>
    ) async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let raises = broken.contains(.windowOrder) ? raises(in: landed, by: target) : []
        let watched = Set(raises)
        let added = connection.addObservedWindows(watched)
        defer { connection.removeObservedWindows(added) }
        let reorders = watched.isEmpty ? nil : Result { () throws(WindowServerError) in try connection.notifications(for: [.windowReordered]) }
        let owners: [CGWindowID: pid_t] = Dictionary(stack.map { window in (window.id, window.ownerPID) }) { first, _ in first }
        let holders: Set<pid_t> = Set(raises.compactMap { number in owners[number] })
        let listed: [(pid_t, [AXUIElement])] = holders.map { pid in (pid, AXUIElementCreateApplication(pid).elements(.windows).elements ?? []) }
        let windows: [pid_t: [AXUIElement]] = Dictionary(uniqueKeysWithValues: listed)
        let owner = raises.isEmpty ? nil : landed.front.map(AXUIElementCreateApplication)
        let key = { owner.flatMap { owner in AXUIElement.listed(owner.rawAttribute(.focusedWindow).value).first?.drawingWindowID } }
        let held = key()
        let raised = raises.map { number in owners[number].flatMap { pid in windows[pid]?.first { window in window.drawingWindowID == number } }?.performAction(.raise) }
        let rekeyed = raised.contains(.success) && key() != held
        let deadline = clock.now.advanced(by: settle)
        let (signals, signal) = AsyncStream<Bool>.makeStream()
        signal.yield(watched.isEmpty)
        let reads = signals.map { @Sendable last in (read: Result { () throws(AutomationError) -> Self in try Self() }, last: last) }
        return try await withTaskGroup(of: Void.self) { group in
            group.addTask {
                switch reorders {
                case .success(let events)?:
                    _ = await Result(catching: { () async throws(WindowServerError) in
                        try await events.filter { event in watched.contains { number in event == .windowReordered(number) } }.forEach { _ in signal.yield(false) }
                    })
                case .failure?, nil: ()
                }
            }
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
