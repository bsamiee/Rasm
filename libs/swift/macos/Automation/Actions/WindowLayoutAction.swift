internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
public import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowLayoutAction: Sendable {
    case place(WindowPlacement)
    case undo
    case redo
    case cycle(id: String, placements: [WindowPlacement], transition: CycleTransition)
    case stash(WindowPlacement, display: Display, edge: Direction, peek: Double)
    case peek
    case reveal
    case restore(display: Display? = nil)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    private static let placeRequest = ElementSnapshotRequest(attributes: [.role, .subrole, .enabled, .position, .size], details: [.settableValue, .window], retryingOmissions: true)

    private func reconcileFrame(_ frame: CGRect?, of window: CGWindowID?) {
        let index = window.flatMap { number in reconciliation.rows.firstIndex { $0.number == number } }
        switch (index, frame) {
        case (let index?, let bounds?): reconciliation.rows[index].frame = bounds
        default: break
        }
    }

    func place(_ element: Element, at frame: CGRect, among windowRecords: IdentifiedArrayOf<WindowRecord>, policy: ActionPolicy) async throws(AutomationError) -> ActionStep.PlannedStep {
        let displays = await Display.screens()
        let read = try await AutomationError.catching { try await element.snapshot(Self.placeRequest) }
        let named = read.window
        let window: CGWindowID? =
            switch read.role {
            case .window: try await AutomationError.catching { try await element.access { $0.drawingWindow(using: windowRecords) } }
            default: nil
            }
        let restrictions = try read.restrictions
        let target: CGWindowID =
            switch (restrictions.writing ?? restrictions.activation, window ?? named) {
            case (let reason?, _): throw reason
            case (nil, nil): throw .absent
            case (nil, let number?): number
            }
        let owned: CGWindowID? =
            switch element.applicationProcess?.pid {
            case instance.process.pid?: window
            default: nil
            }
        let history: CGRect? = owned.flatMap { number in
            switch arrangement.elements[number] {
            case let held? where held != element.element: nil
            default: arrangement.histories[number]?.appliedFrame
            }
        }
        let initial = history ?? read.frame
        let worker = try AutomationError.catching { try accessibility.worker(for: element.receiver()) }
        let change = await connection.setFrame(frame, for: element.element, windowID: target, through: worker, role: read.role, in: displays, policy: policy.frameWrite)
        let written = change.result.mapError(AutomationError.init)
        let restored = change.restorationFailure.map(AutomationError.init)
        let observed: CGRect? =
            switch written[case: \.failure]?[case: \.readBack].flatMap(\.self) {
            case .rect(let actual)?: actual
            case .bool?, .number?, .text?, .date?, nil: nil
            }
        switch (owned, initial, written, initial.flatMap { initial in displays.display(holding: initial) } ?? displays.home(of: frame)) {
        case (let number?, let initial?, .success(let after), let display?) where initial != after:
            arrangement.adopt(element.element, at: number)
            arrangement.histories[number, default: WindowHistory(from: initial, in: display.usableBounds)].record(after, after: initial)
        case (_, _, _, _): ()
        }
        let result: ActionStep.PlannedStep =
            switch (written, observed, restored) {
            case (.success(let after), _, _): .init(window: named, plan: .proven(.value), frame: after, restored: restored)
            case (.failure(let failure), nil, nil): throw failure
            case (.failure(let failure), _, _): .init(window: named, plan: .proven(.unanswered), tried: [.accessibility(failure)], frame: observed, restored: restored)
            }
        reconcileFrame(result.frame, of: owned)
        return result
    }

    func applyArrangement(
        _ request: WindowLayoutAction, at target: ElementReference, among windowRecords: IdentifiedArrayOf<WindowRecord>, motion: ActionStep.WindowMotion, policy: ActionPolicy,
        clock: some Clock<Duration>
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let displays = await Display.screens()
        let id = target.control.flatMap { ref in open[ref].flatMap { _ in elementReferences.located[ref] } }
        let element = try window(target, held: id)
        let worker = try worker(for: element)
        let read = await worker.attributes([.role, .enabled, .position, .size], of: [element])[0]
        let fields = try AutomationError.catching { try read.get() }
        let enabled = try AutomationError.catching { try fields.value(.enabled)?.flag.required() }
        let values = fields.values
        let (number, before, display): (CGWindowID, CGRect, Display) =
            switch (element.drawingWindow(using: windowRecords), values.role, values.frame, values.frame.flatMap({ displays.display(holding: $0) })) {
            case _ where element.process != instance.process.pid: throw .notOpen(nearest: nil)
            case (nil, _, _, _): throw .notOpen(nearest: nil)
            case (_, .window?, _, _) where enabled == false: throw .disabled
            case (let number?, .window?, let frame?, let display?): (number, frame, display)
            case (.some, .window?, .some, nil): throw .outsideDisplays
            default: throw .absent
            }
        arrangement.adopt(element, at: number)
        let initial = arrangement.histories[number]?.appliedFrame ?? before
        let (goal, placement, _) = try arrangement.resolving(request, for: number, on: display, among: displays)
        let animation: FrameMotion =
            switch motion {
            case .animated: await .system()
            case .immediate: .instant
            }
        let held = try window(target, held: id, as: element)
        let placementResult = await connection.setFrame(
            goal, for: held, windowID: number, through: worker, role: .window, in: displays, accepting: placement, motion: animation, policy: policy.frameWrite, clock: clock)
        let written = placementResult.result.mapError(AutomationError.init)
        let restored = placementResult.restorationFailure.map(AutomationError.init)
        let current = Result(catching: { () throws(AutomationError) -> AXUIElement in
            let held = try window(target, held: id, as: element, allowCancelled: true)
            return switch try held.drawingWindow(using: AutomationError.catching { try connection.windows() }) {
            case number: held
            case _: throw stale(target.control)
            }
        })
        let reached: (frame: CGRect?, failure: AutomationError?, arrangement: ArrangementState?) =
            switch (written, current) {
            case (.failure(let failure), .success(let held)):
                (await withTaskCancellationShield { await worker.attributes([.position, .size], of: [held]) }[0][case: \.success]?.values.frame, failure, nil)
            case (.failure(let failure), .failure): (nil, failure, nil)
            case (.success(let settled), .failure(let failure)): (settled, failure, nil)
            case (.success(let settled), .success):
                switch Result(catching: { () throws(AutomationError) in try arrangement.resolving(request, for: number, on: display, among: displays) }) {
                case .success((let still, _, let next)) where still == goal: (settled, nil, next)
                case .success: (settled, AutomationError.readBack(.rect(settled)), nil)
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
        switch current {
        case .success: reconcileFrame(reached.frame, of: number)
        case .failure: break
        }
        return ActionStep.StepOutcome(
            proof: reached.failure == nil ? .value : .unanswered, frame: reached.frame, route: .accessibility, tried: reached.failure.map { [.accessibility($0)] } ?? [], restored: restored)
    }

    private func window(_ target: ElementReference, held id: ElementID?, as expected: AXUIElement? = nil, allowCancelled: Bool = false) throws(AutomationError) -> AXUIElement {
        let halts: [(halted: Bool, reason: AutomationError)] = [(closed, .system(.noSuchProcess)), (!allowCancelled && Task.isCancelled, .cancelled)]
        let held: AXUIElement? =
            switch target {
            case .bound: try? element(target)
            case .control(let ref): id.flatMap { id in open[ref] != nil && elementReferences.located[ref] == id ? elementReferences.handles[id] : nil }
            }
        return switch (halts.first(where: \.halted)?.reason, held, expected) {
        case (let reason?, _, _): throw reason
        case (nil, let element?, nil): element
        case (nil, let element?, let expected?) where element == expected: element
        case (nil, .some, .some), (nil, nil, _): throw stale(target.control)
        }
    }
}

extension ApplicationSession.ArrangementState {
    fileprivate func resolving(
        _ request: WindowLayoutAction, for number: CGWindowID, on display: Display, among displays: [Display]
    ) throws(AutomationError) -> (frame: CGRect, placement: WindowPlacement?, next: Self) {
        var next = self
        let stashed = stash[id: number].flatMap { stashed in displays.first { display in display.id == stashed.displayID } }?.usableBounds
        let resolved: (frame: CGRect?, placement: WindowPlacement?, missing: AutomationError)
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
        case nil: throw resolved.missing
        }
    }
}
