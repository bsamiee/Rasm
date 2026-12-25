internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func applyFrame(
        _ frame: CGRect, to number: CGWindowID, on element: AXUIElement, through worker: ProcessAXWorker, role: NSAccessibility.Role?, displays: [Display], policy: FrameWritePolicy,
        accepting placement: WindowPlacement? = nil, reportingRestorationFailure report: (AutomationError) -> Void
    ) async throws(AutomationError) -> CGRect {
        let (access, pid, tolerance) = (AXWindowAccess.targeted(element, windowID: number, through: worker), worker.pid, policy.readBackTolerance)
        let fitted = { @Sendable (size: CGSize) -> CGRect? in
            switch placement {
            case let placement? where abs(size.width - frame.width) > tolerance || abs(size.height - frame.height) > tolerance: placement.frame(accepting: size)
            case .some, nil: frame
            }
        }
        let (before, target): (CGRect?, CGRect) = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
            try await access.perform(pid: pid) { () throws(WindowServerError) -> (CGRect?, CGRect) in
                let before = try access.frame(number, pid)
                let admits = { (attribute: NSAccessibility.Attribute, changing: Bool) throws(WindowServerError) -> Bool in
                    try role == .window && changing ? access.isSettable(attribute, number, pid) : true
                }
                return switch try admits(.size, before?.size != frame.size) ? frame : placement.flatMap({ _ in before }).flatMap({ current in fitted(current.size) }) {
                case let target? where try admits(.position, before?.origin != target.origin): (before, target)
                case .some, nil: throw .init(.refused)
                }
            }
        }
        let writer = FrameWriter(accessor: access, policy: policy)
        func write(_ goal: CGRect) async throws(AutomationError) -> CGRect {
            let (outcome, restorationFailure) = await writer.apply(goal, to: number, pid: pid, displays: displays)
            switch restorationFailure {
            case let failure?: report(AutomationError(failure))
            case nil: ()
            }
            return switch outcome {
            case .applied(let achieved): achieved
            case .failure(let failure): throw AutomationError(failure)
            case .skippedStale: throw AutomationError(.cancelled)
            }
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
        case nil: throw .init(.readBack(.rect(observed)))
        }
    }

    func applyArrangement(
        _ request: WindowLayoutAction, at ref: Int, motion: ActionStep.WindowMotion, policy: ActionPolicy, clock: some Clock<Duration>
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let displays = await Display.screens()
        let id = open[ref].flatMap { _ in handleStore.located[ref] }
        let element = try window(ref, held: id)
        let worker = try worker(for: element)
        let read = await worker.readAttributes(of: [element], attributes: [.role, .enabled, .position, .size])[0]
        let values: [NSAccessibility.Attribute: AttributeValue] = read[case: \.success]?.values ?? [:]
        let (number, before, display): (CGWindowID, CGRect, Display) =
            switch (
                element.process == instance.process.pid ? element.drawingWindow(using: connection.windows()) : nil, read, values[.role]?.text.map(NSAccessibility.Role.init(rawValue:)),
                values[.enabled], values.frame, values.frame.flatMap { frame in Display.greatestOverlap(for: frame, in: displays) }
            ) {
            case (nil, _, _, _, _, _): throw .init(.notOpen(nearest: nil))
            case (.some, .failure(let failure), _, _, _, _): throw AutomationError(failure)
            case (.some, .success, .some(.window), .bool(value: false), .some, _): throw .init(.disabled)
            case (let number?, .success, .some(.window), _, let frame?, let display?): (number, frame, display)
            case (.some, .success, .some(.window), _, .some, nil): throw .init(.outsideDisplays)
            case (.some, .success, _, _, _, _): throw .init(.absent)
            }
        arrangement.adopt(element, at: number)
        let initial = arrangement.histories[number]?.appliedFrame ?? before
        let (target, placement, _) = try arrangement.resolving(request, for: number, on: display, among: displays)
        let animation: FrameMotion? =
            switch motion {
            case .animated where before != target: FrameMotion(from: before, to: target, policy: await FrameMotionPolicy.system())
            case .animated, .immediate: nil
            }
        let restorations = Mutex<[AutomationError]>([])
        let written = await Result { () async throws(AutomationError) -> CGRect in
            _ = try await animation?.frames(clock: clock).filter { frame in frame != target }.map { [self] frame in
                await Result { () async throws(AutomationError) in
                    try await applyFrame(frame, to: number, on: window(ref, held: id, as: element), through: worker, role: .window, displays: displays, policy: policy.animatedFrameWrite) { failure in
                        restorations.withLock { held in held.append(failure) }
                    }
                }
            }.first { written in written.is(\.failure) }?.get()
            let settling = await Display.screens()
            return try await applyFrame(target, to: number, on: window(ref, held: id, as: element), through: worker, role: .window, displays: settling, policy: policy.frameWrite, accepting: placement)
            { failure in restorations.withLock { held in held.append(failure) } }
        }
        let restored = AutomationError.joined(restorations.withLock { held in held })
        let current = Result(catching: { () throws(AutomationError) -> AXUIElement in
            let held = try window(ref, held: id, as: element, allowCancelled: true)
            return switch held.drawingWindow(using: connection.windows()) {
            case number: held
            case _: throw stale(ref)
            }
        })
        let reached: (frame: CGRect?, failure: AutomationError?, arrangement: ArrangementState?) =
            switch (written, current) {
            case (.failure(let failure), .success(let held)):
                (await withTaskCancellationShield { await worker.readAttributes(of: [held], attributes: [.position, .size]) }[0][case: \.success]?.values.frame, failure, nil)
            case (.failure(let failure), .failure): (nil, failure, nil)
            case (.success(let settled), .failure(let failure)): (settled, failure, nil)
            case (.success(let settled), .success):
                switch Result(catching: { () throws(AutomationError) in try arrangement.resolving(request, for: number, on: display, among: displays) }) {
                case .success((let still, _, let next)) where still == target: (settled, nil, next)
                case .success: (settled, AutomationError(.readBack(.rect(settled))), nil)
                case .failure(let error): (settled, error, nil)
                }
            }
        switch (reached.arrangement, reached.frame, request) {
        case (let next?, let settled?, .place), (let next?, let settled?, .cycle), (let next?, let settled?, .restore):
            arrangement = next
            arrangement.histories[number, default: WindowHistory(from: initial, in: display.usableBounds)].record(settled, after: initial)
        case (let next?, .some, _): arrangement = next
        case (_, _, _): ()
        }
        return ActionStep.StepOutcome(
            proof: reached.failure == nil ? .value : .unanswered, frame: reached.frame,
            tried: reached.failure.map { failure in [ActionStep.StepOutcome.Attempt(route: .accessibility, failure: failure)] } ?? [], restored: restored)
    }

    private func window(_ ref: Int, held id: AccessibilityElement.ID?, as expected: AXUIElement? = nil, allowCancelled: Bool = false) throws(AutomationError) -> AXUIElement {
        let halts: [(halted: Bool, reason: AutomationError.Reason)] = [(closed, .system(.noSuchProcess)), (!allowCancelled && Task.isCancelled, .cancelled)]
        let held: AXUIElement? =
            switch ref {
            case ..<0:
                switch Result(catching: { () throws(AutomationError) in try scopedElement(ElementReference(session: referenceScope, slot: ~ref)).element }) {
                case .success(let element): element
                case .failure: nil
                }
            default: id.flatMap { id in handleStore.handles[id] }
            }
        return switch (halts.first(where: \.halted)?.reason, held, expected) {
        case (let reason?, _, _): throw .init(reason)
        case (nil, let element?, nil): element
        case (nil, let element?, let expected?) where element == expected: element
        case (nil, .some, .some), (nil, nil, _): throw stale(ref)
        }
    }
}

extension ApplicationSession.ArrangementState {
    fileprivate func resolving(
        _ request: WindowLayoutAction, for number: CGWindowID, on display: Display, among displays: [Display]
    ) throws(AutomationError) -> (frame: CGRect, placement: WindowPlacement?, next: Self) {
        var next = self
        let stashed = stash[id: number].flatMap { stashed in displays.first { display in display.id == stashed.displayID } }?.usableBounds
        let resolved: (frame: CGRect?, placement: WindowPlacement?, missing: AutomationError.Reason)
        switch request {
        case .place(let placement): resolved = (placement.frame, placement, .absent)
        case .undo: resolved = (next.histories[number]?.undo(), nil, .absent)
        case .redo: resolved = (next.histories[number]?.redo(), nil, .absent)
        case .cycle(let id, let placements, let transition):
            let stepped = cycles[number, default: CycleProgress()].stepping(id, through: Array(placements.indices), transition: transition)
            next.cycles[number] = stepped.progress
            resolved = (stepped.step.map { index in placements[index].frame }, stepped.step.map { index in placements[index] }, .absent)
        case .stash(let placement, let target, let edge, let peek):
            let window = StashedWindow(id: number, edge: edge, restoredFrame: placement.frame, displayID: target.id, peekWidth: peek)
            next.stash.stash(window, in: target.usableBounds)
            resolved = (displays.contains { display in display.id == target.id && display.bounds == target.bounds } ? window.frame(in: target.usableBounds) : nil, nil, .outsideDisplays)
        case .peek:
            next.stash[id: number]?.isRevealed = false
            resolved = (stashed.flatMap { bounds in next.stash[id: number]?.frame(in: bounds) }, nil, .absent)
        case .reveal:
            next.stash[id: number]?.isRevealed = true
            resolved = (stashed.flatMap { bounds in next.stash[id: number]?.frame(in: bounds) }, nil, .absent)
        case .restore(let target): resolved = (next.stash.remove(id: number)?.restoredFrame ?? histories[number]?.initialFrame(in: (target ?? display).usableBounds), nil, .absent)
        }
        return switch resolved.frame {
        case let frame?: (frame, resolved.placement, next)
        case nil: throw .init(resolved.missing)
        }
    }
}
