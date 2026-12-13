internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [FRAME_WRITES]

    func applyFrame(
        _ frame: CGRect, to number: CGWindowID, on element: AXUIElement, role: NSAccessibility.Role?, workAreas: [Display.WorkArea], policy: FrameWritePolicy,
        accepting placement: WindowPlacement? = nil, reportingRestorationFailure report: (AutomationError) -> Void
    ) async throws(AutomationError) -> CGRect {
        let before = element.frame
        let tolerance = policy.readBackTolerance
        let fitted = { (size: CGSize) -> CGRect? in
            switch placement {
            case let placement? where abs(size.width - frame.width) > tolerance || abs(size.height - frame.height) > tolerance: placement.frame(accepting: size)
            case .some, nil: frame
            }
        }
        let admits = { (attribute: NSAccessibility.Attribute, changing: Bool) throws(AutomationError) -> Bool in try role == .window && changing ? element.settable(attribute) : true }
        let pid: pid_t =
            switch element.process {
            case let pid?: pid
            case nil: throw .init(subject: element.diagnosticName, reason: .notOpen(nearest: []))
            }
        let target: CGRect =
            switch try admits(.size, before?.size != frame.size) ? frame : placement.flatMap({ _ in before }).flatMap({ current in fitted(current.size) }) {
            case let target? where try admits(.position, before?.origin != target.origin): target
            case .some: throw .init(subject: "\(NSAccessibility.Attribute.position.rawValue) of \(element.diagnosticName)", reason: .refused)
            case nil: throw .init(subject: "\(NSAccessibility.Attribute.size.rawValue) of \(element.diagnosticName)", reason: .refused)
            }
        let write = { [connection] (goal: CGRect) async throws(AutomationError) -> CGRect in
            let (outcome, restorationFailure) = await FrameWriter(accessor: .targeted(element, windowID: number, pid: pid, connectionID: connection.sharedConnectionID), policy: policy).apply(
                goal, to: number, pid: pid, workAreas: workAreas.map(\.displayFrame))
            let observed: Result<CGRect, AutomationError> =
                switch outcome {
                case .applied(let frame): .success(frame)
                case .failure(let error): .failure(AutomationError(error))
                case .skippedStale: .failure(AutomationError(subject: element.diagnosticName, reason: .cancelled))
                }
            _ = restorationFailure.map { failure in report(AutomationError(failure)) }
            return try observed.get()
        }
        let observed = try await Result(catching: { () async throws(AutomationError) in try await before == target ? target : write(target) }).flatMapError {
            failure -> Result<CGRect, AutomationError> in
            switch (placement, failure.reason[case: \.readBack].flatMap(\.self)) {
            case (_?, .rect(let actual)): .success(actual)
            case (nil, _), (_?, nil), (_?, .bool), (_?, .number), (_?, .text), (_?, .date): .failure(failure)
            }
        }.get()
        return switch fitted(observed.size) {
        case let goal? where abs(observed.minX - goal.minX) > tolerance || abs(observed.minY - goal.minY) > tolerance: try await write(goal)
        case .some: observed
        case nil: throw .init(subject: "frame of \(element.diagnosticName)", reason: .readBack(.rect(observed)))
        }
    }

    // --- [WINDOW_ARRANGEMENT]

    func applyArrangement(
        _ request: WindowArrangement, at ref: Int, motion: ActionStep.WindowMotion, policy: ActionPolicy, clock: some Clock<Duration>
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let workAreas = await Display.workAreas()
        let id = ref < 0 ? AccessibilityElement.ID(rawValue: ~ref) : open[ref].flatMap { _ in handleStore.located[ref] }
        let element = try window(ref, held: id)
        let read = element.attributes([.role, .enabled, .position, .size])
        let (number, before, display): (CGWindowID, CGRect, DisplayFrame) =
            switch (
                element.process == instance.process.pid ? element.drawingWindow(using: connection.windows()) : nil, read.answer, read.values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)),
                read.values[.enabled], read.values.frame, read.values.frame.flatMap { frame in DisplayFrame.greatestOverlap(for: frame, in: workAreas.map(\.displayFrame)) }
            ) {
            case (nil, _, _, _, _, _): throw .init(subject: "window ref \(ref)", reason: .notOpen(nearest: []))
            case (.some, .success, .some(.window), .bool(value: false), .some, _): throw .init(subject: element.diagnosticName, reason: .disabled)
            case let (number?, .success, .some(.window), _, frame?, display?): (number, frame, display)
            case (.some, .success, .some(.window), _, .some, nil): throw .init(subject: "display of \(element.diagnosticName)", reason: .outsideDisplays)
            case (.some, .success, _, _, _, _): throw .init(subject: element.diagnosticName, reason: .absent)
            case (.some, let answer, _, _, _, _): throw element.failure(answer, reading: "window attributes")
            }
        _ = arrangement.arrangementWindows[number].flatMap { held in held == element ? nil : number }.map { stale in forgetArrangement(of: stale) }
        let initial = arrangement.windowLedger.entries[number]?.lastAppliedFrame ?? before
        let (target, placement, _) = try arrangement.resolving(request, for: number, on: display, among: workAreas, named: element.diagnosticName)
        let animation: FrameMotion? =
            switch motion {
            case .animated where before != target: FrameMotion(from: before, to: target, policy: await FrameMotionPolicy.system())
            case .animated, .immediate: nil
            }
        let restorationFailures = Mutex<[AutomationError?]>([])
        let written = await Result { () async throws(AutomationError) -> CGRect in
            _ = try await animation?.frames(clock: clock).filter { frame in frame != target }.map { [self] frame in
                await Result { () async throws(AutomationError) in
                    try await applyFrame(frame, to: number, on: window(ref, held: id, as: element), role: .window, workAreas: workAreas, policy: policy.animatedFrameWrite) { failure in
                        restorationFailures.withLock { failures in failures.append(failure) }
                    }
                }
            }.first { written in written.is(\.failure) }?.get()
            let settling = await Display.workAreas()
            return try await applyFrame(target, to: number, on: window(ref, held: id, as: element), role: .window, workAreas: settling, policy: policy.frameWrite, accepting: placement) { failure in
                restorationFailures.withLock { failures in failures.append(failure) }
            }
        }
        let restored = AutomationError.joined(restorationFailures.withLock { failures in failures }, subject: element.diagnosticName)
        let current = Result(catching: { () throws(AutomationError) -> AXUIElement in
            let held = try window(ref, held: id, as: element, allowCancelled: true)
            return switch held.drawingWindow(using: connection.windows()) {
            case number: held
            case _: throw stale(ref)
            }
        })
        switch (written, current) {
        case (.failure(let failure), _):
            let actual = current[case: \.success]?.attributes([.position, .size])
            return ActionStep.StepOutcome(
                proof: .unanswered, frame: actual?.answer == .success ? actual?.values.frame : nil, tried: [ActionStep.StepOutcome.Attempt(route: .accessibility, failure: failure)],
                restored: restored)
        case (.success(let settled), .failure(let failure)):
            return ActionStep.StepOutcome(proof: .unanswered, frame: settled, tried: [ActionStep.StepOutcome.Attempt(route: .accessibility, failure: failure)], restored: restored)
        case (.success(let settled), .success):
            switch Result(catching: { () throws(AutomationError) in try arrangement.resolving(request, for: number, on: display, among: workAreas, named: element.diagnosticName) }) {
            case .success(let (still, _, commit)) where still == target:
                commit(&arrangement)
                arrangement.windowLedger =
                    switch request {
                    case .place, .cycle, .restore: arrangement.windowLedger.recording(settled, previousFrame: initial, for: number, in: display)
                    case .undo, .redo, .stash, .peek, .reveal: arrangement.windowLedger
                    }
                arrangement.arrangementWindows[number] = element
                return ActionStep.StepOutcome(proof: .value, frame: settled, restored: restored)
            case .success:
                let changed = AutomationError(subject: "arrangement of \(element.diagnosticName)", reason: .readBack(.rect(settled)))
                return ActionStep.StepOutcome(proof: .unanswered, frame: settled, tried: [ActionStep.StepOutcome.Attempt(route: .accessibility, failure: changed)], restored: restored)
            case .failure(let error):
                return ActionStep.StepOutcome(proof: .unanswered, frame: settled, tried: [ActionStep.StepOutcome.Attempt(route: .accessibility, failure: error)], restored: restored)
            }
        }
    }

    func arrangementHistory(for window: CGWindowID) throws(AutomationError) -> (initial: CGRect, stash: StashEntry<CGWindowID>?)? {
        switch (closed ? nil : arrangement.arrangementWindows[window], arrangement.windowLedger.entries[window]?.initialFrame) {
        case let (held?, initial?):
            try applicationElement.elements(.windows).contains(held) && held.drawingWindow(using: connection.windows()) == window ? (initial, arrangement.stashLedger.entries[window]) : nil
        case (nil, _), (_, nil): nil
        }
    }

    private func window(_ ref: Int, held id: AccessibilityElement.ID?, as expected: AXUIElement? = nil, allowCancelled: Bool = false) throws(AutomationError) -> AXUIElement {
        let halts: [(halted: Bool, reason: AutomationError.Reason)] = [(closed, .system(.noSuchProcess)), (!allowCancelled && Task.isCancelled, .cancelled)]
        let held =
            switch ref {
            case ..<0: try? scopedElement(ElementReference(session: referenceScope, slot: ~ref)).element
            default: id.flatMap { id in handleStore.handles[id] }
            }
        return switch (halts.first(where: \.halted)?.reason, held, expected) {
        case (let reason?, _, _): throw .init(subject: instance.displayName, reason: reason)
        case (nil, let element?, nil): element
        case let (nil, element?, expected?) where element == expected: element
        case (nil, .some, .some), (nil, nil, _): throw stale(ref)
        }
    }
}

extension ApplicationSession.ArrangementState {
    fileprivate func resolving(
        _ request: WindowArrangement, for number: CGWindowID, on display: DisplayFrame, among workAreas: [Display.WorkArea], named name: @autoclosure () -> String
    ) throws(AutomationError) -> (frame: CGRect, placement: WindowPlacement?, commit: (inout Self) -> Void) {
        let stashed = stashLedger.entries[number].flatMap { entry in workAreas.first { area in area.id == entry.displayID.rawValue } }?.usableBounds
        return switch request {
        case .place(let placement): (placement.frame, placement, { _ in })
        case .undo: try settling(windowLedger.undo(for: number), into: \.windowLedger, missing: .init(subject: "undo frame of \(name())", reason: .absent))
        case .redo: try settling(windowLedger.redo(for: number), into: \.windowLedger, missing: .init(subject: "redo frame of \(name())", reason: .absent))
        case .cycle(let id, let placements, let transition):
            switch cycleStore.stepping(CycleKey(windowID: number, cycleID: id), through: Array(placements.indices), transition: transition) {
            case let (store, index?): (placements[index].frame, placements[index], { state in state.cycleStore = store })
            case (_, nil): throw .init(subject: "cycle placement of \(name())", reason: .absent)
            }
        case .stash(let placement, let target, let edge, let peek):
            try settling(
                stashLedger.stashing(number, edge: edge, restoredFrame: placement.frame, on: target, peekSize: peek).ledger.framing(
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
        _ step: (Part, CGRect?), into part: WritableKeyPath<Self, Part>, otherwise fallback: CGRect? = nil, missing: @autoclosure () -> AutomationError
    ) throws(AutomationError) -> (frame: CGRect, placement: WindowPlacement?, commit: (inout Self) -> Void) {
        switch (step, fallback) {
        case let ((next, frame?), _): (frame, nil, { state in state[keyPath: part] = next })
        case let ((_, nil), frame?): (frame, nil, { _ in })
        case ((_, nil), nil): throw missing()
        }
    }
}

extension StashLedger { fileprivate func framing(_ window: WindowID, in bounds: CGRect?) -> (Self, CGRect?) { (self, bounds.flatMap { usable in stashedFrame(for: window, in: usable) }) } }
