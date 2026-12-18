internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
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
        return front == after.front ? stack.prefix { window in window.ownerPID == front }.map(\.id).filter(covered.contains).reversed() : []
    }

    func broken(in after: Self, by target: pid_t, aimed: CGWindowID?, consented: Bool) -> [ActionStep.StepOutcome.Disturbance.Invariant] {
        let frame = { (standing: Self) in aimed.flatMap { number in standing.stack.first { window in window.id == number }?.bounds } }
        let moved = frame(self).flatMap { was in frame(after).map { now in was.origin != now.origin && was.size == now.size } } == true
        let warped = motion == after.motion && pointer.flatMap { was in after.pointer.map { now in was != now } } == true
        let behind = !consented && front != target
        let found: [ActionStep.StepOutcome.Disturbance.Invariant?] = [
            warped ? .pointer : nil, behind && after.front == target ? .front : nil, !consented && keyFocus != target && after.keyFocus == target ? .keyFocus : nil,
            behind && !covered(in: after, by: target).isEmpty ? .windowOrder : nil, moved ? .windowFrame : nil
        ]
        return found.compactMap(\.self)
    }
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

    func repaired(to landed: Self, by target: pid_t, aimed: CGWindowID?, consented: Bool) throws(AutomationError) -> [ActionStep.StepOutcome.Disturbance] {
        let broken = broken(in: landed, by: target, aimed: aimed, consented: consented)
        let raises = broken.contains(.windowOrder) ? raises(in: landed, by: target) : []
        let owner = raises.isEmpty ? nil : landed.front.map(AXUIElementCreateApplication)
        let key = { owner.flatMap { owner in AXUIElement.listed(owner.rawAttribute(.focusedWindow).value).first?.drawingWindowID } }
        let held = key()
        let windows: [AXUIElement] = owner?.elements(.windows).elements ?? []
        let raised = raises.map { number in windows.first { window in window.drawingWindowID == number }?.performAction(.raise) }
        let rekeyed = raised.contains(.success) && key() != held
        let settled = try broken.isEmpty ? landed : Self()
        let remaining = self.broken(in: settled, by: target, aimed: aimed, consented: consented)
        return broken.map { invariant in ActionStep.StepOutcome.Disturbance(invariant: invariant, repaired: !remaining.contains(invariant)) }
            + (rekeyed ? [ActionStep.StepOutcome.Disturbance(invariant: .keyWindow, repaired: false)] : [])
    }
}
