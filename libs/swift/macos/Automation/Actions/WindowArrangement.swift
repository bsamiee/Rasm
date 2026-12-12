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
internal import Tagged
package import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [FRAME_WRITES]

    static func applyFrame(
        _ frame: CGRect, to windowID: CGWindowID, on element: AXUIElement, from before: CGRect?, role: NSAccessibility.Role?, workAreas: [Display.WorkArea], connectionID: Int32,
        policy: FrameWritePolicy, acceptingSizeFor placement: WindowPlacement? = nil
    ) async throws(DomainError<AutomationReason>) -> CGRect {
        let tolerance = CGFloat(policy.readBackTolerance)
        let fitted = { (size: CGSize) -> CGRect? in
            switch placement {
            case let placement? where abs(size.width - frame.width) > tolerance || abs(size.height - frame.height) > tolerance: placement.frame(accepting: size)
            case .some, nil: frame
            }
        }
        let (pid, resizable): (pid_t, Bool) =
            switch element.process {
            case let pid?: (pid, role == .window && before?.size != frame.size ? try element.settable(.size) : true)
            case nil: throw .init(subject: element.diagnosticName, reason: .notOpen(nearest: []))
            }
        let target: CGRect =
            switch resizable ? frame : placement.flatMap({ _ in before }).flatMap({ current in fitted(current.size) }) {
            case let target? where role == .window && before?.origin != target.origin ? try element.settable(.position) : true: target
            case .some: throw .init(subject: "\(NSAccessibility.Attribute.position.rawValue) of \(element.diagnosticName)", reason: .refused)
            case nil: throw .init(subject: "\(NSAccessibility.Attribute.size.rawValue) of \(element.diagnosticName)", reason: .refused)
            }
        let write = { (goal: CGRect) async throws(DomainError<AutomationReason>) -> CGRect in
            try await DomainError<AutomationReason>.catching {
                try await FrameWriter.apply(goal, to: windowID, on: element, pid: pid, connectionID: connectionID, policy: policy, workAreas: workAreas.map(\.displayFrame))
            }
        }
        let observed = try await Result(catching: { () async throws(DomainError<AutomationReason>) in try await (before == target ? target : write(target)) }).flatMapError {
            error -> Result<CGRect, DomainError<AutomationReason>> in
            switch (error.reason, placement) {
            case (.readBack(.rect(let actual)), .some): .success(actual)
            case (_, _): .failure(error)
            }
        }.get()
        return switch fitted(observed.size) {
        case let goal? where abs(observed.minX - goal.minX) > tolerance || abs(observed.minY - goal.minY) > tolerance: try await write(goal)
        case .some: observed
        case nil: throw .init(subject: "frame of \(element.diagnosticName)", reason: .readBack(.rect(observed)))
        }
    }
}

extension ApplicationSession {
    // --- [WINDOW_ARRANGEMENT]

    func applyArrangement(_ request: WindowArrangement, at ref: Int, motion: ActionStep.WindowMotion, policy: ActionPolicy) async throws(DomainError<AutomationReason>) -> CGRect {
        let workAreas = await Display.workAreas()
        let id = open[ref].flatMap { _ in handleStore.located[ref] }
        let element = try window(ref, held: id)
        let read = element.attributes([.role, .enabled, .position, .size])
        let (number, before, display): (CGWindowID, CGRect, DisplayFrame) =
            switch (
                element.process == instance.process.pid ? element.drawingWindow(using: WindowCatalog(connection: connection).allWindows()) : nil, read.answer,
                read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)), read.values.frame,
                read.values.frame.flatMap { frame in DisplayFrame.greatestOverlap(for: frame, in: workAreas.map(\.displayFrame)) }
            ) {
            case (nil, _, _, _, _): throw .init(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
            case (.some, .success, .some(.window), .some, _) where read.values[.enabled]?.bool == false: throw .init(subject: element.diagnosticName, reason: .disabled)
            case let (number?, .success, .some(.window), frame?, display?): (number, frame, display)
            case (.some, .success, .some(.window), .some, nil): throw .init(subject: "display of \(element.diagnosticName)", reason: .outsideDisplays)
            case (.some, .success, _, _, _): throw .init(subject: element.diagnosticName, reason: .absent)
            case (.some, let answer, _, _, _): throw element.failure(answer, reading: "window attributes")
            }
        _ = arrangement.arrangementWindows[number].flatMap { held in held == element ? nil : number }.map { stale in forgetArrangement(of: stale) }
        let initial = arrangement.windowLedger.entries[number]?.lastAppliedFrame ?? before
        let (target, placement, commit) = try arrangement.resolving(request, for: number, on: display, among: workAreas, named: element.diagnosticName)
        commit(&arrangement)
        let frames: AsyncStream<CGRect>? =
            switch motion {
            case .animated where before != target: FrameMotion(from: before, to: target, policy: await MotionPolicy.system()).frames()
            case .animated, .immediate: nil
            }
        _ = try await frames?.filter { frame in frame != target }.map { [self] frame in
            await Result { () async throws(DomainError<AutomationReason>) in
                try await ActionStep.applyFrame(
                    frame, to: number, on: window(ref, held: id, as: element), from: element.frame, role: .window, workAreas: workAreas, connectionID: connection.sharedConnectionID,
                    policy: policy.animatedFrameWrite)
            }
        }.first { written in written.is(\.failure) }?.get()
        let refreshed = await Display.workAreas()
        let settled = try await ActionStep.applyFrame(
            target, to: number, on: window(ref, held: id, as: element), from: element.frame, role: .window, workAreas: refreshed, connectionID: connection.sharedConnectionID,
            policy: policy.frameWrite, acceptingSizeFor: placement)
        arrangement.windowLedger =
            switch request {
            case .place, .cycle, .restore: arrangement.windowLedger.recording(settled, previousFrame: initial, for: number, in: display)
            case .undo, .redo, .stash, .peek, .reveal: arrangement.windowLedger
            }
        arrangement.arrangementWindows[number] = element
        return settled
    }

    package func arrangementHistory(for window: CGWindowID) throws(DomainError<AutomationReason>) -> (initial: CGRect, stash: StashEntry<CGWindowID>?)? {
        switch (arrangement.arrangementWindows[window], arrangement.windowLedger.entries[window]?.initialFrame) {
        case let (held?, initial?) where !closed:
            try applicationElement.elements(.windows).contains(held) && held.drawingWindow(using: WindowCatalog(connection: connection).allWindows()) == window
                ? (initial, arrangement.stashLedger.entries[window]) : nil
        case (_, _): nil
        }
    }

    private func window(_ ref: Int, held id: AccessibilityElement.ID?, as expected: AXUIElement? = nil) throws(DomainError<AutomationReason>) -> AXUIElement {
        switch id.flatMap({ held in handleStore.handles[held] }) {
        case _ where closed: throw .init(subject: instance.displayName, reason: .system(.noSuchProcess))
        case _ where Task.isCancelled: throw .init(subject: "window ref \(ref)", reason: .cancelled)
        case let element? where expected.map { held in held == element } ?? true: element
        case .some, nil: throw .init(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
        }
    }
}

extension ApplicationSession.ArrangementState {
    fileprivate func resolving(
        _ request: WindowArrangement, for number: CGWindowID, on display: DisplayFrame, among workAreas: [Display.WorkArea], named name: @autoclosure () -> String
    ) throws(DomainError<AutomationReason>) -> (frame: CGRect, placement: WindowPlacement?, commit: (inout Self) -> Void) {
        let stashed = stashLedger.entries[number].flatMap { entry in workAreas.first { area in area.id == entry.displayID.rawValue } }?.usableBounds
        return switch request {
        case .place(let placement): (placement.frame, placement, { _ in })
        case .undo: try settling(windowLedger.undo(for: number), into: \.windowLedger, missing: .init(subject: "undo frame of \(name())", reason: .absent))
        case .redo: try settling(windowLedger.redo(for: number), into: \.windowLedger, missing: .init(subject: "redo frame of \(name())", reason: .absent))
        case .cycle(let id, let placements, let transition):
            switch cycleStore.stepping(key: CycleKey(windowID: number, cycleID: id), actionIDs: Array(placements.indices), transition: transition) {
            case let (store, index?, _): (placements[index].frame, placements[index], { state in state.cycleStore = store })
            case (_, nil, _): throw .init(subject: "cycle placement of \(name())", reason: .absent)
            }
        case .stash(let placement, let target, let edge, let peek):
            try settling(
                stashLedger.stashing(number, edge: edge, restoredFrame: placement.frame, on: target, peekSize: peek).framing(
                    number, in: workAreas.contains { area in area.id == target.id.rawValue && area.bounds == target.bounds } ? target.usableBounds : nil), into: \.stashLedger,
                missing: .init(subject: "stash display of \(name())", reason: .outsideDisplays))
        case .peek: try settling(stashLedger.settingRevealed(false, for: number).framing(number, in: stashed), into: \.stashLedger, missing: .init(subject: "stash of \(name())", reason: .absent))
        case .reveal: try settling(stashLedger.settingRevealed(true, for: number).framing(number, in: stashed), into: \.stashLedger, missing: .init(subject: "stash of \(name())", reason: .absent))
        case .restore(let target):
            try settling(
                stashLedger.unstashing(number), into: \.stashLedger, otherwise: windowLedger.initialFrame(for: number, mappedTo: target ?? display),
                missing: .init(subject: "initial frame of \(name())", reason: .absent))
        }
    }

    private func settling<Part>(
        _ step: (Part, CGRect?), into part: WritableKeyPath<Self, Part>, otherwise fallback: CGRect? = nil, missing: @autoclosure () -> DomainError<AutomationReason>
    ) throws(DomainError<AutomationReason>) -> (frame: CGRect, placement: WindowPlacement?, commit: (inout Self) -> Void) {
        switch (step, fallback) {
        case let ((next, frame?), _): (frame, nil, { state in state[keyPath: part] = next })
        case let (_, frame?): (frame, nil, { _ in })
        case (_, nil): throw missing()
        }
    }
}

extension StashLedger { fileprivate func framing(_ window: WindowID, in bounds: CGRect?) -> (Self, CGRect?) { (self, bounds.flatMap { usable in stashedFrame(for: window, in: usable) }) } }
