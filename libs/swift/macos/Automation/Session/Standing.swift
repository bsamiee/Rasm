internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct Standing: Sendable {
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
    let stack: [WindowRecord]
    var windows: IdentifiedArrayOf<WindowRecord> = []

    func covered(in after: Self, by target: pid_t) -> [CGWindowID] {
        let stood: [CGWindowID: Int] = Dictionary(stack.indexed().map { rank, window in (window.id, rank) }) { first, _ in first }
        let reach = stack.firstIndex { window in window.ownerPID == target } ?? stack.endIndex
        let risen = after.stack.indexed().filter { _, window in window.ownerPID == target }
        return after.stack.indexed().filter { rank, window in
            window.ownerPID != target
                && stood[window.id].map { before in risen.contains { above, riser in above < rank && riser.bounds.intersects(window.bounds) && (stood[riser.id] ?? reach) > before } } == true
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
        let warped =
            switch (pointer, after.pointer) {
            case (let was?, let now?): was.motion == now.motion && was.location != now.location
            case (nil, _), (_, nil): false
            }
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
        let settled = try await reads.first { read, last in last || read[case: \.success].map { standing in !left(standing).contains(.windowOrder) } != false }.map { read, _ throws(AutomationError) in
            try read.get()
        }
        let remaining = settled.map(left) ?? Set(broken)
        let restoredPointer = pointer.map { was in settled?.pointer?.location == was.location } == true
        return broken.map { invariant in ActionStep.StepOutcome.Disturbance(invariant: invariant, repaired: invariant == .pointer ? restoredPointer : !remaining.contains(invariant)) }
            + (rekeyed ? [ActionStep.StepOutcome.Disturbance(invariant: .keyWindow, repaired: false)] : [])
    }
}

extension Standing {
    private static let motions: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]

    init(pointer: Pointer?, front: pid_t?, keyFocus: pid_t?, listing windows: IdentifiedArrayOf<WindowRecord>, stacked numbers: [CGWindowID]) {
        let stacked = numbers.compactMap { number in windows[id: number] }
        let level = CGWindowLevelForKey(.normalWindow)
        self.init(pointer: pointer, front: front, keyFocus: keyFocus, stack: stacked.filter { record in record.level == level }, windows: IdentifiedArray(stacked + windows) { front, _ in front })
    }

    init(on connection: ServerConnection, reading fields: WindowRecord.Fields = []) throws(AutomationError) {
        let holders = try AutomationError.catching { (front: try ProcessSerial.frontProcess(), keyFocus: try ProcessSerial.keyFocusProcess()) }
        let pointer = Pointer(
            locating: { CGEvent(source: nil)?.location }, counting: { Self.motions.reduce(0) { total, type in total &+ CGEventSource.counterForEventType(.hidSystemState, eventType: type) } })
        let windows = try AutomationError.catching { try connection.windows(reading: fields) }
        self.init(pointer: pointer, front: holders.front, keyFocus: holders.keyFocus, listing: windows, stacked: ServerConnection.stackedWindowIDs)
    }

    func repaired(
        to landed: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>, on connection: ServerConnection, through accessibility: AccessibilityService,
        within settle: Duration, clock: some Clock<Duration>
    ) async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let broken = broken(in: landed, by: target, aimed: aimed, granted: granted)
        return broken.isEmpty ? [] : try await restoring(broken, to: landed, by: target, aimed: aimed, granted: granted, on: connection, through: accessibility, within: settle, clock: clock)
    }

    private func restoring(
        _ broken: [ActionStep.StepOutcome.Disturbance.Invariant], to landed: Self, by target: pid_t, aimed: CGWindowID?, granted: Set<ActionStep.StepOutcome.Disturbance.Invariant>,
        on connection: ServerConnection, through accessibility: AccessibilityService, within settle: Duration, clock: some Clock<Duration>
    ) async throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let raises = broken.contains(.windowOrder) ? raises(in: landed, by: target) : []
        let watched = Set(raises)
        let added = connection.updateNotifiedWindows { (windows: inout Set<CGWindowID>) -> Set<CGWindowID> in
            let missing = watched.subtracting(windows)
            windows.formUnion(missing)
            return missing
        }
        defer { connection.updateNotifiedWindows { windows in windows.subtract(added) } }
        let reorders = watched.isEmpty ? nil : Result { () throws(WindowServerError) in try connection.notifications(for: [.windowReordered]) }
        let owners: [CGWindowID: pid_t] = Dictionary(stack.map { window in (window.id, window.ownerPID) }) { first, _ in first }
        let holders: Set<pid_t> = Set(raises.compactMap { number in owners[number] })
        let front = raises.isEmpty ? nil : landed.front
        let read: [(pid: pid_t, windows: [CGWindowID: AXElementHandle], focused: CGWindowID?)] = await holders.concurrentMap { pid in
            do throws(AutomationError) {
                let (windows, focused) = try await accessibility.ask(AXUIElementCreateApplication(pid)) { application -> ([CGWindowID: AXElementHandle], CGWindowID?) in
                    let read = application.attributes(pid == front ? [.windows, .focusedWindow] : [.windows])
                    let byID = Dictionary(read.elements(.windows).compactMap { window in window.drawingWindowID.map { id in (id, AXElementHandle(window)) } }) { first, _ in first }
                    return (byID, read.elements(.focusedWindow).first?.drawingWindowID)
                }
                return (pid, windows, focused)
            } catch { return (pid, [:], nil) }
        }
        let windows: [pid_t: [CGWindowID: AXElementHandle]] = Dictionary(uniqueKeysWithValues: read.map { entry in (entry.pid, entry.windows) })
        let key = { () async -> CGWindowID? in
            switch front {
            case nil: return nil
            case let pid?:
                do throws(AutomationError) {
                    return try await accessibility.ask(AXUIElementCreateApplication(pid)) { application in application.attributes([.focusedWindow]).elements(.focusedWindow).first?.drawingWindowID }
                } catch { return nil }
            }
        }
        let held: CGWindowID? =
            switch front.flatMap({ pid in read.first { entry in entry.pid == pid } }) {
            case let entry?: entry.focused
            case nil: await key()
            }
        let raised = await raises.async.compactMap { number in owners[number].flatMap { pid in windows[pid]?[number] } }.reduce(into: 0) { raised, window in
            do throws(AutomationError) {
                let isRaised = try await accessibility.ask(window.element) { window in window.performAction(.raise) == .success }
                raised += isRaised ? 1 : 0
            } catch {}
        }
        let rekeyed = raised > 0 ? await key() != held : false
        let deadline = clock.now.advanced(by: settle)
        let (signals, signal) = AsyncStream<Bool>.makeStream()
        signal.yield(watched.isEmpty)
        let reads = signals.map { @Sendable last in (read: Result { () throws(AutomationError) -> Self in try Self(on: connection) }, last: last) }
        return try await withDiscardingTaskGroup { group in
            group.addTask {
                switch reorders {
                case .success(let events)?:
                    _ = await Result(catching: { () async throws(WindowServerError) in
                        try await events.filter { event in watched.contains { number in event == .window(number, .reordered) } }.forEach { _ in signal.yield(false) }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Set<ActionStep.StepOutcome.Disturbance.Invariant> {
    static var foreground: Self { [.front, .keyFocus, .windowOrder] }
    static var opening: Self { [.keyFocus] }
}
