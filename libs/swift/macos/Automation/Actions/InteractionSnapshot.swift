internal import AccessibilityControl
internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import MacOSSPI
internal import OrderedCollections
internal import Processes
internal import Synchronization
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
            case .some, nil: return nil
            }
        }
    }

    let pointer: Pointer?
    let front: pid_t?
    let keyFocus: pid_t?
    let stack: IdentifiedArrayOf<WindowRecord>
    let windows: IdentifiedArrayOf<WindowRecord>

    func covered(in after: Self, by target: pid_t) -> some Collection<CGWindowID> {
        let foremost = stack.firstIndex { $0.ownerPID == target } ?? stack.endIndex
        let targets = after.stack.indexed().compactMap { index, window in window.ownerPID == target ? (before: position(of: window) ?? foremost, after: index, frame: window.bounds) : nil }
        return after.stack.indexed().lazy.compactMap { index, window -> CGWindowID? in
            let isCovered = position(of: window).map { prior in targets.contains { $0.after < index && $0.before > prior && $0.frame.intersects(window.bounds) } } == true
            return isCovered && window.ownerPID != target ? window.id : nil
        }
    }

    func raises(in after: Self, by target: pid_t) -> [CGWindowID] {
        let lowest = front == after.front ? covered(in: after, by: target).lazy.compactMap(stack.index(id:)).max() : nil
        return lowest.map { index in stack[...index].reversed().compactMap { original in after.position(of: original) == nil ? nil : original.id } } ?? []
    }

    func broken(
        in after: Self, by target: pid_t, posting posted: CGWindowID?, permitting permitted: Set<ActionStep.StepOutcome.Disturbance.Invariant>
    ) -> [ActionStep.StepOutcome.Disturbance.Invariant] {
        let moved = posted.flatMap { stack[id: $0] }.flatMap { original in
            after.stack[id: original.id].map { current in original.sameOwner(as: current) && original.bounds.size == current.bounds.size && original.bounds.origin != current.bounds.origin }
        }
        let warped = pointer.flatMap { was in after.pointer.map { now in was.motion == now.motion && was.location != now.location } }
        let behind = front != target
        let changes: [(invariant: ActionStep.StepOutcome.Disturbance.Invariant, changed: Bool)] = [
            (.pointer, warped == true), (.front, behind && after.front == target), (.keyFocus, keyFocus != target && after.keyFocus == target),
            (.windowOrder, behind && !permitted.contains(.windowOrder) && !covered(in: after, by: target).isEmpty), (.windowFrame, moved == true)
        ]
        return changes.compactMap { $0.changed && !permitted.contains($0.invariant) ? $0.invariant : nil }
    }

    func disturbances(
        _ broken: [ActionStep.StepOutcome.Disturbance.Invariant], rekeyed: Bool, settling reads: some AsyncSequence<(read: Result<Self, AutomationError>, last: Bool), Never> & Sendable,
        by target: pid_t, posting posted: CGWindowID?, permitting permitted: Set<ActionStep.StepOutcome.Disturbance.Invariant>
    ) async -> (disturbances: [ActionStep.StepOutcome.Disturbance], failure: AutomationError?) {
        let outcomes = reads.compactMap { read, last -> Result<(remaining: [ActionStep.StepOutcome.Disturbance.Invariant], sample: Self), AutomationError>? in
            switch read {
            case .failure(let error): return .failure(error)
            case .success(let sample):
                let remaining = self.broken(in: sample, by: target, posting: posted, permitting: permitted)
                return last || !remaining.contains(.windowOrder) ? .success((remaining, sample)) : nil
            }
        }
        let outcome = await outcomes.first { _ in true }
        let settled = outcome?.success
        let remaining = settled?.remaining ?? broken
        let repairs = broken.map { invariant in
            let repaired =
                switch invariant {
                case .pointer: pointer != nil && pointer?.location == settled?.sample.pointer?.location
                case .front: settled != nil && front == settled?.sample.front
                case .keyFocus: settled != nil && keyFocus == settled?.sample.keyFocus
                case .windowOrder, .windowFrame, .keyWindow: !remaining.contains(invariant)
                }
            return ActionStep.StepOutcome.Disturbance(invariant: invariant, repaired: repaired)
        }
        return (repairs + (rekeyed ? [ActionStep.StepOutcome.Disturbance(invariant: .keyWindow, repaired: false)] : []), outcome?.failure)
    }

    private func position(of window: WindowRecord) -> Int? { stack.index(id: window.id).flatMap { stack[$0].sameOwner(as: window) ? $0 : nil } }
}

extension InteractionSnapshot {
    private static let motions: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]

    init(pointer: Pointer?, front: pid_t?, keyFocus: pid_t?, listing windows: IdentifiedArrayOf<WindowRecord>, stacked numbers: [CGWindowID]) {
        let ordered = numbers.compactMap { windows[id: $0] }
        let level = CGWindowLevelForKey(.normalWindow)
        let stack = IdentifiedArray(ordered.lazy.filter { $0.level == level }) { first, _ in first }
        self.init(pointer: pointer, front: front, keyFocus: keyFocus, stack: stack, windows: IdentifiedArray(ordered + windows) { first, _ in first })
    }

    init(on connection: ServerConnection, reading fields: WindowRecord.Fields = [], front: pid_t? = nil) throws(AutomationError) {
        let holders = try AutomationError.catching { (front: try front ?? ProcessSerial.frontProcess(), keyFocus: try ProcessSerial.keyFocusProcess()) }
        let pointer = Pointer(
            locating: { CGEvent(source: nil)?.location }, counting: { Self.motions.reduce(0) { total, type in total &+ CGEventSource.counterForEventType(.hidSystemState, eventType: type) } })
        let windows = try AutomationError.catching { try connection.windows(reading: fields) }
        let stack = try AutomationError.catching { try ServerConnection.windowIDs(.onscreen) }
        self.init(pointer: pointer, front: holders.front, keyFocus: holders.keyFocus, listing: windows, stacked: stack)
    }

    func repairDisturbances(
        after: Self, current: Result<Self, AutomationError>, by target: pid_t, posting posted: CGWindowID?, permitting permitted: Set<ActionStep.StepOutcome.Disturbance.Invariant>,
        on connection: ServerConnection, within settle: Duration, clock: some Clock<Duration>
    ) async -> (disturbances: [ActionStep.StepOutcome.Disturbance], failure: AutomationError?) {
        let broken = broken(in: after, by: target, posting: posted, permitting: permitted)
        let raises = broken.contains(.windowOrder) ? current.success.map { self.raises(in: $0, by: target) } ?? [] : []
        let registration = Result { () throws(WindowServerError) -> ServerConnection.Notifications? in
            try raises.isEmpty ? nil : connection.notifications(for: [.windowReordered, .frontmostApplicationChanged], windows: Set(raises))
        }
        let notifications: ServerConnection.Notifications
        switch registration {
        case .success(let stream?): notifications = stream
        case .success(nil) where broken.isEmpty: return ([], current.failure)
        case .failure, .success(nil):
            let settled = await disturbances(broken, rekeyed: false, settling: [(read: current, last: true)].async, by: target, posting: posted, permitting: permitted)
            return (settled.disturbances, AutomationError([registration.failure.map(AutomationError.init), settled.failure]))
        }
        let interrupted = Atomic<Bool>(false)
        let (updates, update) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        @Sendable func interrupt() {
            interrupted.store(true, ordering: .relaxed)
            update.finish()
        }
        return await withTaskGroup(of: AutomationError?.self) { group in
            group.addImmediateTask {
                defer { interrupt() }
                do throws(WindowServerError) {
                    var events = notifications.makeAsyncIterator()
                    while let event = try await events.next(isolation: nil) {
                        switch event {
                        case .frontmostApplicationChanged(let pid) where pid != front: interrupt()
                        case .frontmostApplicationChanged, .window, .application, .activeSpaceChanged, .missionControlChanged, .secureInputChanged: update.yield(false)
                        }
                    }
                    return nil
                } catch { return AutomationError(error) }
            }
            let held = await keyWindow(of: front, on: connection)
            let raised = await raise(raises, on: connection) { interrupted.load(ordering: .relaxed) }
            let key = await keyWindow(of: raised.isMoved ? front : nil, on: connection)
            let rekeyed = raised.isMoved && held.failure == nil && key.failure == nil && key != held
            let deadline = clock.now.advanced(by: settle)
            group.addTask {
                defer { update.finish() }
                do {
                    try await clock.sleep(until: deadline, tolerance: .zero)
                    return nil
                } catch { return Task.isCancelled ? nil : AutomationError(error) }
            }
            let reads = chain([false].async, updates, [true].async).map { last in
                (read: Result { () throws(AutomationError) in try Self(on: connection) }, last: last || interrupted.load(ordering: .relaxed))
            }
            let settled = await disturbances(broken, rekeyed: rekeyed, settling: reads, by: target, posting: posted, permitting: permitted)
            notifications.cancel()
            group.cancelAll()
            let failures = await Array(group.compactMap(\.self))
            return (settled.disturbances, AutomationError([settled.failure, held.failure, key.failure] + raised.failures + failures))
        }
    }

    private func keyWindow(of front: pid_t?, on connection: ServerConnection) async -> Result<CGWindowID?, AutomationError> {
        await Result { () async throws(AutomationError) in
            switch front {
            case let pid?: try await AutomationError.catching { try await connection.focusedWindow(of: pid) }
            case nil: nil
            }
        }
    }

    private func raise(_ raises: [CGWindowID], on connection: ServerConnection, until interrupted: @escaping @Sendable () -> Bool) async -> (isMoved: Bool, failures: [AutomationError]) {
        let request = ElementSnapshotRequest(attributes: [.windows, .focusedWindow, .mainWindow], retryingOmissions: true)
        let owners = OrderedSet(raises.compactMap { stack[id: $0]?.ownerPID })
        let found = await owners.concurrentMap { pid in
            await Result { () async throws(AutomationError) -> (windows: [(CGWindowID, Element)], failures: [AutomationError]) in
                let process = try AutomationError.catching(ProcessInstance(of: pid), as: AutomationError.system)
                let listed = try await AutomationError.catching { try await connection.accessibility.application(process).snapshot(request) }.windowCandidates
                let records = await listed.elements.concurrentMap { window in
                    await Result { () async throws(AutomationError) in try await AutomationError.catching { try await connection.window(for: window, reading: []) } }
                }
                let windows = zip(listed.elements, records).compactMap { window, record in
                    record.success.flatMap(\.self).flatMap { current in stack[id: current.id]?.sameOwner(as: current) == true ? (current.id, window) : nil }
                }
                return (windows, listed.failures.map { AutomationError($0) } + records.compactMap(\.failure))
            }
        }
        let elements = Dictionary(found.compactMap { $0.success?.windows }.joined()) { first, _ in first }
        var failures = found.flatMap { entry in entry.failure.map { [$0] } ?? entry.success?.failures ?? [] }
        var moved = false
        do throws(AutomationError) {
            var windows = raises.lazy.compactMap { elements[$0] }.makeIterator()
            while let window = windows.next(), !interrupted(), try ProcessSerial.frontPID == front {
                do throws(AccessibilityError) {
                    let raised = try await window.access(priority: .high, call: .action) { raw throws(AccessibilityError) in
                        let isInterrupted = interrupted()
                        return try isInterrupted ? false : raw.perform(.raise) == .success
                    }
                    moved = raised || moved
                } catch { failures.append(AutomationError(error)) }
            }
        } catch { failures.append(error) }
        return (moved, failures)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<ActionStep.StepOutcome.Disturbance.Invariant> {
    static var foreground: Self { [.front, .keyFocus, .windowOrder] }
    static var opening: Self { [.keyFocus] }
}
