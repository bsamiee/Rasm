import AppKit
@unsafe @preconcurrency import ApplicationServices
package import CoreGraphics
import Desktop
import Foundation
import OrderedCollections
package import WindowLayout
package import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

let frameTolerance: CGFloat = 1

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
        acceptingSizeFor placement: WindowPlacement? = nil,
        suspendEnhancedUserInterface: Bool = true,
        verifyReadBack: Bool = true,
    ) async throws(AutomationError) -> CGRect {
        let matchesSize = { (first: CGSize, second: CGSize) in
            abs(first.width - second.width) <= frameTolerance && abs(first.height - second.height) <= frameTolerance
        }
        let matchesOrigin = { (first: CGPoint, second: CGPoint) in
            abs(first.x - second.x) <= frameTolerance && abs(first.y - second.y) <= frameTolerance
        }
        let fitted: (CGSize) -> CGRect? = { size in
            guard let placement, !matchesSize(size, frame.size) else { return frame }
            return placement.frame(accepting: size)
        }
        let pid = element.process ?? 0
        let sizing = before?.size != frame.size
        let resizable = role == .window && sizing ? try element.settable(.size) : true
        guard let target = resizable ? frame : before.flatMap({ current in placement == nil ? nil : fitted(current.size) }) else {
            throw AutomationError(subject: "\(NSAccessibility.Attribute.size.rawValue) of \(element.diagnosticName)", reason: .refused)
        }
        if let before, before.origin == target.origin, before.size == target.size { return before }
        let movable = role == .window ? try element.settable(.position) : true
        if before?.origin != target.origin, !movable {
            throw AutomationError(subject: "\(NSAccessibility.Attribute.position.rawValue) of \(element.diagnosticName)", reason: .refused)
        }
        let moveFirst = role == .window && before.map { current in movesBeforeResizing(current, to: target, in: workAreas) } == true
        let mode: FrameWriteMode =
            switch (moveFirst, resizable && sizing) {
                case (true, _): .positionThenSize
                case (false, true): .tripleSet
                case (false, false): .positionThenSize
            }
        let application = AXUIElement.application(for: pid)
        let accessor = AXWindowAccess(
            frame: { _, _ throws(WindowServerError) in element.frame },
            role: { _, _ throws(WindowServerError) in element.role },
            isSettable: { attribute, _, _ throws(WindowServerError) in
                let status = element.isSettable(attribute)
                guard status.answer == .success || status.answer == .noValue || status.answer == .attributeUnsupported else {
                    throw WindowServerError(status.answer, subject: attribute.rawValue, process: pid, call: .attribute)
                }
                return status.settable
            },
            writeFrameAttribute: { attribute, value, _, _ throws(WindowServerError) in
                let encoded: AXValue? =
                    switch value {
                        case .rect(let rect):
                            attribute == .position ? AXValue.encode(rect.origin) : AXValue.encode(rect.size)
                        case .point(let point): AXValue.encode(point)
                        case .size(let size): AXValue.encode(size)
                        case .bool, .number, .text, .date, .range: nil
                    }
                guard let encoded else {
                    throw WindowServerError(subject: attribute.rawValue, reason: .invalidValue(value))
                }
                let answer = element.writeAttribute(attribute, value: encoded)
                guard answer == .success else {
                    throw WindowServerError(answer, subject: attribute.rawValue, process: pid, call: .attribute)
                }
            },
            enhancedUserInterface: { _ throws(WindowServerError) in
                let read = application.value(.enhancedUserInterface)
                guard read.answer == .success || read.answer == .noValue || read.answer == .attributeUnsupported else {
                    throw WindowServerError(read.answer, subject: NSAccessibility.Attribute.enhancedUserInterface.rawValue, process: pid, call: .attribute)
                }
                return read.value?.bool == true
            },
            setEnhancedUserInterface: { enabled, _ throws(WindowServerError) in
                let answer = application.writeAttribute(.enhancedUserInterface, value: enabled as CFBoolean)
                guard answer == .success else {
                    throw WindowServerError(answer, subject: NSAccessibility.Attribute.enhancedUserInterface.rawValue, process: pid, call: .attribute)
                }
            },
            performRaise: { _, _ throws(WindowServerError) in
                let answer = element.performAction(.raise)
                guard answer == .success else {
                    throw WindowServerError(answer, subject: NSAccessibility.Action.raise.rawValue, process: pid, call: .action)
                }
            },
        )
        let policy = FrameWritePolicy(
            mode: mode,
            suspendEnhancedUserInterface: suspendEnhancedUserInterface,
            verifyReadBack: verifyReadBack,
            readBackTolerance: Double(frameTolerance),
        )
        let observed: CGRect = try await Result { () async throws(WindowServerError) -> CGRect in
            try await FrameWriter.apply(target, to: windowID, pid: pid, accessor: accessor, policy: policy)
        }
        .mapError(AutomationError.init)
        .get()
        guard let goal = fitted(observed.size) else {
            throw AutomationError(subject: "frame of \(element.diagnosticName)", reason: .readBack(.rect(observed)))
        }
        if !matchesOrigin(observed.origin, goal.origin), let repositioned = AXValue.encode(goal.origin) {
            let answer = element.writeAttribute(.position, value: repositioned)
            guard answer == .success else {
                throw AutomationError(answer, subject: NSAccessibility.Attribute.position.rawValue, process: pid, call: .attribute)
            }
            return element.frame ?? goal
        }
        return observed
    }

    static func movesBeforeResizing(_ current: CGRect, to requested: CGRect, in workAreas: [Display.WorkArea]) -> Bool {
        guard DisplayFrame.isUsableRect(current), DisplayFrame.isUsableRect(requested),
            let destination = workAreas.first(where: { area in area.bounds.contains(requested) }),
            let source = DisplayFrame.greatestOverlap(for: current, in: workAreas.map(\.displayFrame))
                .flatMap({ matched in workAreas.first { area in area.id == matched.id } }),
            source.id == destination.id, source.usableBounds.insetBy(dx: -frameTolerance, dy: -frameTolerance).contains(current)
        else { return false }
        let overflow = { (rect: CGRect, bounds: CGRect) in
            max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX) + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
        }
        return overflow(CGRect(origin: requested.origin, size: current.size), destination.usableBounds) + frameTolerance
            < overflow(CGRect(origin: current.origin, size: requested.size), source.usableBounds)
    }
}

extension ApplicationSession {
    // --- [WINDOW_ARRANGEMENT]

    func applyArrangement(_ arrangement: WindowArrangement, at ref: Int, motion: ActionStep.WindowMotion) async throws(AutomationError) -> CGRect {
        let workAreas = await Display.workAreas()
        guard !closed else { throw AutomationError(subject: instance.application.name, reason: .system(.noSuchProcess)) }
        guard !Task.isCancelled else { throw AutomationError(subject: instance.application.name, reason: .cancelled) }
        guard open[ref] != nil, let id = located[ref], let element = handles[id] else {
            throw AutomationError(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
        }
        let catalog = WindowCatalog(connection: connection)
        let windowRecords = catalog.allWindows(options: [.spaces])
        guard element.process == instance.process.pid, let number = element.drawingWindow(using: windowRecords) else {
            throw AutomationError(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
        }
        let read = element.attributes([.role, .enabled])
        guard read.answer == .success else { throw element.failure(read.answer, reading: "window attributes") }
        let role = read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:))
        guard role == .window, let before = element.frame else { throw AutomationError(subject: element.diagnosticName, reason: .absent) }
        guard read.values[.enabled]?.bool != false else { throw AutomationError(subject: element.diagnosticName, reason: .disabled) }
        if let previous = arrangementWindows[number], previous != element { forgetArrangement(of: number) }
        motionCoordinator.cancel(windowID: number)
        let displayFrames = workAreas.map(\.displayFrame)
        guard let currentDisplay = DisplayFrame.greatestOverlap(for: before, in: displayFrames) else {
            throw AutomationError(subject: "display of \(element.diagnosticName)", reason: .outsideDisplays)
        }
        let initial = windowLedger.entries[number]?.lastAppliedFrame ?? before
        let (targetFrame, acceptingPlacement): (CGRect, WindowPlacement?) =
            switch arrangement {
                case .place(let placement):
                    (placement.frame, placement)
                case .undo:
                    try { () throws(AutomationError) -> (CGRect, WindowPlacement?) in
                        let stepped = windowLedger.undo(for: number)
                        guard let frame = stepped.frame else { throw AutomationError(subject: "undo frame of \(element.diagnosticName)", reason: .absent) }
                        windowLedger = stepped.ledger
                        return (frame, nil)
                    }()
                case .redo:
                    try { () throws(AutomationError) -> (CGRect, WindowPlacement?) in
                        let stepped = windowLedger.redo(for: number)
                        guard let frame = stepped.frame else { throw AutomationError(subject: "redo frame of \(element.diagnosticName)", reason: .absent) }
                        windowLedger = stepped.ledger
                        return (frame, nil)
                    }()
                case .cycle(let cycleID, let placements, let transition):
                    try { () throws(AutomationError) -> (CGRect, WindowPlacement?) in
                        let indices = Array(placements.indices)
                        let key = CycleKey(windowID: number, cycleID: cycleID)
                        let stepped = cycleStore.stepping(key: key, actionIDs: indices, transition: transition)
                        guard let index = stepped.selectedIndex else { throw AutomationError(subject: "cycle placement of \(element.diagnosticName)", reason: .absent) }
                        cycleStore = stepped.store
                        let chosen = placements[index]
                        return (chosen.frame, chosen)
                    }()
                case .stash(let placement, let display, let edge, let peek):
                    try { () throws(AutomationError) -> (CGRect, WindowPlacement?) in
                        guard workAreas.contains(where: { area in area.id == display.id && area.bounds == display.bounds }) else {
                            throw AutomationError(subject: "stash display of \(element.diagnosticName)", reason: .outsideDisplays)
                        }
                        let nextStash = stashLedger.stashing(number, edge: edge, restoredFrame: placement.frame, on: display, peekSize: peek)
                        guard let stashed = nextStash.stashedFrame(for: number, in: display.usableBounds) else {
                            throw AutomationError(subject: "stash frame of \(element.diagnosticName)", reason: .absent)
                        }
                        stashLedger = nextStash
                        return (stashed, nil)
                    }()
                case .peek, .reveal:
                    try { () throws(AutomationError) -> (CGRect, WindowPlacement?) in
                        guard let entry = stashLedger.entries[number],
                            let area = workAreas.first(where: { area in area.id == entry.displayID })
                        else {
                            throw AutomationError(subject: "stash of \(element.diagnosticName)", reason: .absent)
                        }
                        let cursor =
                            switch arrangement {
                                case .reveal: CGPoint(x: area.usableBounds.midX, y: area.usableBounds.midY)
                                default: CGPoint(x: area.usableBounds.midX, y: area.usableBounds.midY).applying(.init(translationX: area.usableBounds.width, y: 0))
                            }
                        let nextStash = stashLedger.updatingReveal(for: number, cursor: cursor, in: area.usableBounds)
                        guard let frame = nextStash.stashedFrame(for: number, in: area.usableBounds) else {
                            throw AutomationError(subject: "stash frame of \(element.diagnosticName)", reason: .absent)
                        }
                        stashLedger = nextStash
                        return (frame, nil)
                    }()
                case .restore(let display):
                    try { () throws(AutomationError) -> (CGRect, WindowPlacement?) in
                        let resolvedDisplay = display ?? currentDisplay
                        let unstashed = stashLedger.unstashing(number)
                        if let restored = unstashed.restoredFrame {
                            stashLedger = unstashed.ledger
                            return (restored, nil)
                        }
                        guard let restored = windowLedger.initialFrame(for: number, mappedTo: resolvedDisplay) else {
                            throw AutomationError(subject: "initial frame of \(element.diagnosticName)", reason: .absent)
                        }
                        return (restored, nil)
                    }()
            }
        let policy = await MainActor.run { MotionPolicy.system() }
        if case .animated = motion, before != targetFrame, !policy.reducedMotion {
            let motion = FrameMotion(from: before, to: targetFrame, policy: policy)
            for await intermediate in motion.frames() {
                guard !closed, !Task.isCancelled, handles[id] == element else { break }
                _ = try await ActionStep.applyFrame(
                    intermediate,
                    to: number,
                    on: element,
                    from: element.frame,
                    role: role,
                    workAreas: workAreas,
                    suspendEnhancedUserInterface: false,
                    verifyReadBack: false,
                )
            }
            guard !closed else { throw AutomationError(subject: instance.application.name, reason: .system(.noSuchProcess)) }
            guard !Task.isCancelled else { throw AutomationError(subject: "window ref \(ref)", reason: .cancelled) }
        }
        let refreshedAreas = await Display.workAreas()
        let settled = try await ActionStep.applyFrame(
            targetFrame,
            to: number,
            on: element,
            from: element.frame,
            role: role,
            workAreas: refreshedAreas,
            acceptingSizeFor: acceptingPlacement,
        )
        switch arrangement {
            case .place, .cycle, .restore:
                windowLedger = windowLedger.recording(settled, previousFrame: initial, for: number, in: currentDisplay)
            case .undo, .redo, .stash, .peek, .reveal:
                break
        }
        arrangementWindows[number] = element
        return settled
    }

    package func arrangementHistory(for window: CGWindowID) throws(AutomationError) -> (initial: CGRect, stash: StashEntry<CGWindowID>?)? {
        guard !closed, let held = arrangementWindows[window], let initial = windowLedger.entries[window]?.initialFrame,
            try applicationElement.elements(.windows).contains(held),
            held.drawingWindow(using: WindowCatalog(connection: connection).allWindows(options: [.spaces])) == window
        else { return nil }
        return (initial, stashLedger.entries[window])
    }
}
