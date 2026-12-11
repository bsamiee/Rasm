internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
package import CoreGraphics
internal import Desktop
package import Errors
internal import OrderedCollections
internal import Processes
internal import System
package import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [FRAME_WRITES]

    static func applyFrame(
        _ frame: CGRect,
        to windowID: CGWindowID,
        on element: AXUIElement,
        from before: CGRect?,
        role: NSAccessibility.Role?,
        workAreas: [Display.WorkArea],
        connectionID: Int32,
        policy: FrameWritePolicy,
        acceptingSizeFor placement: WindowPlacement? = nil,
    ) async throws(DomainError<AutomationReason>) -> CGRect {
        let frameTolerance = CGFloat(policy.readBackTolerance)
        let matchesSize = { (first: CGSize, second: CGSize) in
            abs(first.width - second.width) <= frameTolerance && abs(first.height - second.height) <= frameTolerance
        }
        let fitted: (CGSize) -> CGRect? = { size in
            guard let placement, !matchesSize(size, frame.size) else { return frame }
            return placement.frame(accepting: size)
        }
        guard let pid = element.process else {
            throw DomainError<AutomationReason>(subject: element.diagnosticName, reason: .notOpen(nearest: []))
        }
        let sizing = before?.size != frame.size
        let resizable = role == .window && sizing ? try element.settable(.size) : true
        guard let target = resizable ? frame : before.flatMap({ current in placement == nil ? nil : fitted(current.size) }) else {
            throw DomainError<AutomationReason>(subject: "\(NSAccessibility.Attribute.size.rawValue) of \(element.diagnosticName)", reason: .refused)
        }
        guard before != target else { return target }
        let movable = role == .window ? try element.settable(.position) : true
        guard before?.origin == target.origin || movable else {
            throw DomainError<AutomationReason>(subject: "\(NSAccessibility.Attribute.position.rawValue) of \(element.diagnosticName)", reason: .refused)
        }
        let displays = workAreas.map(\.displayFrame)
        let observed =
            switch await Result(catching: { () async throws(DomainError<WindowServerReason>) in
                try await FrameWriter.apply(
                    target,
                    to: windowID,
                    on: element,
                    pid: pid,
                    connectionID: connectionID,
                    policy: policy,
                    workAreas: displays,
                )
            }) {
                case .success(let actual): actual
                case .failure(let error) where placement != nil:
                    switch error.reason {
                        case .readBack(.rect(let actual)): actual
                        default: throw DomainError<AutomationReason>(error)
                    }
                case .failure(let error): throw DomainError<AutomationReason>(error)
            }
        guard let goal = fitted(observed.size) else {
            throw DomainError<AutomationReason>(subject: "frame of \(element.diagnosticName)", reason: .readBack(.rect(observed)))
        }
        guard abs(observed.minX - goal.minX) > frameTolerance || abs(observed.minY - goal.minY) > frameTolerance else { return observed }
        do throws(DomainError<WindowServerReason>) {
            return try await FrameWriter.apply(
                goal,
                to: windowID,
                on: element,
                pid: pid,
                connectionID: connectionID,
                policy: policy,
                workAreas: displays,
            )
        } catch {
            throw DomainError<AutomationReason>(error)
        }
    }
}

extension ApplicationSession {
    // --- [WINDOW_ARRANGEMENT]

    func applyArrangement(_ arrangement: WindowArrangement, at ref: Int, motion: ActionStep.WindowMotion, policy: ActionPolicy) async throws(DomainError<AutomationReason>) -> CGRect {
        let workAreas = await Display.workAreas()
        guard !closed else { throw DomainError<AutomationReason>(subject: instance.displayName, reason: .system(.noSuchProcess)) }
        guard !Task.isCancelled else { throw DomainError<AutomationReason>(subject: instance.displayName, reason: .cancelled) }
        guard open[ref] != nil, let id = handleStore.located[ref], let element = handleStore.handles[id] else {
            throw DomainError<AutomationReason>(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
        }
        let catalog = WindowCatalog(connection: connection)
        let windowRecords = catalog.allWindows(options: [.spaces])
        guard element.process == instance.process.pid, let number = element.drawingWindow(using: windowRecords) else {
            throw DomainError<AutomationReason>(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
        }
        let read = element.attributes([.role, .enabled])
        guard read.answer == .success else { throw element.failure(read.answer, reading: "window attributes") }
        let role = read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:))
        guard role == .window, let before = element.frame else { throw DomainError<AutomationReason>(subject: element.diagnosticName, reason: .absent) }
        guard read.values[.enabled]?.bool != false else { throw DomainError<AutomationReason>(subject: element.diagnosticName, reason: .disabled) }
        if let previous = self.arrangement.arrangementWindows[number], previous != element { forgetArrangement(of: number) }
        let displayFrames = workAreas.map(\.displayFrame)
        guard let currentDisplay = DisplayFrame.greatestOverlap(for: before, in: displayFrames) else {
            throw DomainError<AutomationReason>(subject: "display of \(element.diagnosticName)", reason: .outsideDisplays)
        }
        let initial = self.arrangement.windowLedger.entries[number]?.lastAppliedFrame ?? before
        let (targetFrame, acceptingPlacement): (CGRect, WindowPlacement?) = try resolveArrangement(
            arrangement,
            for: number,
            element: element,
            currentDisplay: currentDisplay,
            workAreas: workAreas,
        )
        let motionPolicy = await MainActor.run { MotionPolicy.system() }
        if case .animated = motion, before != targetFrame, !motionPolicy.reducedMotion {
            let motion = FrameMotion(from: before, to: targetFrame, policy: motionPolicy)
            for await intermediate in motion.frames() {
                guard !closed, !Task.isCancelled, handleStore.handles[id] == element else { break }
                _ = try await ActionStep.applyFrame(
                    intermediate,
                    to: number,
                    on: element,
                    from: element.frame,
                    role: role,
                    workAreas: workAreas,
                    connectionID: connection.sharedConnectionID,
                    policy: policy.animatedFrameWrite,
                )
            }
            guard !closed else { throw DomainError<AutomationReason>(subject: instance.displayName, reason: .system(.noSuchProcess)) }
            guard !Task.isCancelled else { throw DomainError<AutomationReason>(subject: "window ref \(ref)", reason: .cancelled) }
        }
        let refreshedAreas = await Display.workAreas()
        guard !closed else { throw DomainError<AutomationReason>(subject: instance.displayName, reason: .system(.noSuchProcess)) }
        guard !Task.isCancelled else { throw DomainError<AutomationReason>(subject: "window ref \(ref)", reason: .cancelled) }
        guard handleStore.handles[id] == element else { throw DomainError<AutomationReason>(subject: "window ref \(ref)", reason: .notOpen(nearest: [])) }
        let settled = try await ActionStep.applyFrame(
            targetFrame,
            to: number,
            on: element,
            from: element.frame,
            role: role,
            workAreas: refreshedAreas,
            connectionID: connection.sharedConnectionID,
            policy: policy.frameWrite,
            acceptingSizeFor: acceptingPlacement,
        )
        switch arrangement {
            case .place, .cycle, .restore:
                self.arrangement.windowLedger = self.arrangement.windowLedger.recording(settled, previousFrame: initial, for: number, in: currentDisplay)
            case .undo, .redo, .stash, .peek, .reveal:
                break
        }
        self.arrangement.arrangementWindows[number] = element
        return settled
    }

    private func resolveArrangement(
        _ arrangement: WindowArrangement,
        for number: CGWindowID,
        element: AXUIElement,
        currentDisplay: DisplayFrame,
        workAreas: [Display.WorkArea],
    ) throws(DomainError<AutomationReason>) -> (CGRect, WindowPlacement?) {
        switch arrangement {
            case .place(let placement):
                return (placement.frame, placement)
            case .undo:
                let stepped = self.arrangement.windowLedger.undo(for: number)
                guard let frame = stepped.frame else { throw DomainError<AutomationReason>(subject: "undo frame of \(element.diagnosticName)", reason: .absent) }
                self.arrangement.windowLedger = stepped.ledger
                return (frame, nil)
            case .redo:
                let stepped = self.arrangement.windowLedger.redo(for: number)
                guard let frame = stepped.frame else { throw DomainError<AutomationReason>(subject: "redo frame of \(element.diagnosticName)", reason: .absent) }
                self.arrangement.windowLedger = stepped.ledger
                return (frame, nil)
            case .cycle(let cycleID, let placements, let transition):
                let stepped = self.arrangement.cycleStore.stepping(key: CycleKey(windowID: number, cycleID: cycleID), actionIDs: Array(placements.indices), transition: transition)
                guard let index = stepped.selectedIndex else { throw DomainError<AutomationReason>(subject: "cycle placement of \(element.diagnosticName)", reason: .absent) }
                self.arrangement.cycleStore = stepped.store
                let chosen = placements[index]
                return (chosen.frame, chosen)
            case .stash(let placement, let display, let edge, let peek):
                guard workAreas.contains(where: { area in area.id == display.id && area.bounds == display.bounds }) else {
                    throw DomainError<AutomationReason>(subject: "stash display of \(element.diagnosticName)", reason: .outsideDisplays)
                }
                let nextStash = self.arrangement.stashLedger.stashing(number, edge: edge, restoredFrame: placement.frame, on: display, peekSize: peek)
                guard let stashed = nextStash.stashedFrame(for: number, in: display.usableBounds) else {
                    throw DomainError<AutomationReason>(subject: "stash frame of \(element.diagnosticName)", reason: .absent)
                }
                self.arrangement.stashLedger = nextStash
                return (stashed, nil)
            case .peek:
                return try updateStashReveal(for: number, element: element, workAreas: workAreas, revealed: false)
            case .reveal:
                return try updateStashReveal(for: number, element: element, workAreas: workAreas, revealed: true)
            case .restore(let display):
                let unstashed = self.arrangement.stashLedger.unstashing(number)
                if let restored = unstashed.restoredFrame {
                    self.arrangement.stashLedger = unstashed.ledger
                    return (restored, nil)
                }
                guard let restored = self.arrangement.windowLedger.initialFrame(for: number, mappedTo: display ?? currentDisplay) else {
                    throw DomainError<AutomationReason>(subject: "initial frame of \(element.diagnosticName)", reason: .absent)
                }
                return (restored, nil)
        }
    }

    private func updateStashReveal(
        for number: CGWindowID,
        element: AXUIElement,
        workAreas: [Display.WorkArea],
        revealed: Bool,
    ) throws(DomainError<AutomationReason>) -> (CGRect, WindowPlacement?) {
        guard let entry = arrangement.stashLedger.entries[number],
            let area = workAreas.first(where: { area in area.id == entry.displayID })
        else {
            throw DomainError<AutomationReason>(subject: "stash of \(element.diagnosticName)", reason: .absent)
        }
        let nextStash = arrangement.stashLedger.settingRevealed(revealed, for: number)
        guard let frame = nextStash.stashedFrame(for: number, in: area.usableBounds) else {
            throw DomainError<AutomationReason>(subject: "stash frame of \(element.diagnosticName)", reason: .absent)
        }
        arrangement.stashLedger = nextStash
        return (frame, nil)
    }

    package func arrangementHistory(for window: CGWindowID) throws(DomainError<AutomationReason>) -> (initial: CGRect, stash: StashEntry<CGWindowID>?)? {
        guard !closed, let held = arrangement.arrangementWindows[window], let initial = arrangement.windowLedger.entries[window]?.initialFrame,
            try applicationElement.elements(.windows).contains(held),
            held.drawingWindow(using: WindowCatalog(connection: connection).allWindows(options: [.spaces])) == window
        else { return nil }
        return (initial, arrangement.stashLedger.entries[window])
    }
}
