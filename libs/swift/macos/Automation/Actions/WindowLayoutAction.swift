internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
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

extension ApplicationSession.ArrangementState {
    struct Decision: Equatable, Sendable {
        enum Effect: Equatable, Sendable {
            case record
            case traverse(isUndo: Bool)
            case cycle(id: String, occurrence: Int?, transition: CycleTransition)
            case stash(StashedWindow<CGWindowID>, evicting: [StashedWindow<CGWindowID>])
        }

        let frame: CGRect
        let placement: WindowPlacement?
        let bounds: CGRect
        let effect: Effect

        fileprivate var evicted: [StashedWindow<CGWindowID>] {
            switch effect {
            case .stash(_, let evicted): evicted
            case .record, .traverse, .cycle: []
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    private static let placeRequest = ElementSnapshotRequest(attributes: [.role, .subrole, .enabled, .position, .size], details: [.settableValue, .window], retryingOmissions: true)

    func place(
        _ element: Element, for target: ElementReference, at frame: CGRect, among windowRecords: IdentifiedArrayOf<WindowRecord>, policy: ActionPolicy
    ) async throws(AutomationError) -> ActionStep.PlannedStep {
        let watch = try AutomationError.catching { try Display.reconfigurations() }
        defer { extendLifetime(watch) }
        let read = try await AutomationError.catching { try await element.snapshot(Self.placeRequest) }
        let restrictions = try read.restrictions
        try (restrictions.writing ?? restrictions.activation)?.raise()
        let peers = SessionElement(element)
        let drawn = try AutomationError.catching { try read.metadata.window.required(or: .missing).get() }
        let window = read.role == .window ? drawn.flatMap { number in peers.flatMap { windowRecords.projected(number, receiver: $0.receiver.pid, owner: $0.owner.pid)?.id } } : nil
        let number = try AutomationError.require(window ?? drawn, or: .absent)
        let displays = try await Display.settled()
        let expected = elementReferences.identities[element.rawValue].map { (id: $0, binding: element) }
        _ = try scopedElement(target, matching: expected)
        let worker = try AutomationError.catching { try accessibility.worker(for: element.receiver()) }
        let change = await connection.setFrame(frame, for: element, windowID: number, through: worker, role: read.role, in: displays, policy: policy.frameWrite)
        let written = change.result.mapError(AutomationError.init)
        let restored = change.restorationFailure.map(AutomationError.init)
        let observed: CGRect? =
            switch written {
            case .success(let achieved): achieved
            case .failure(.readBack(.rect(let actual)?)): actual
            case .failure: nil
            }
        let owned = element.applicationProcess == instance.process ? window : nil
        let settled = await Result { () async throws(AutomationError) -> CGRect in
            let achieved = try written.get()
            switch (owned, peers, read.frame) {
            case (let number?, let peers?, let departure?) where departure != achieved:
                let screens = try await withTaskCancellationShield { () async throws(AutomationError) in try await Display.settled() }
                _ = try scopedElement(target, matching: expected)
                let (before, bounds) = (usableBounds(around: departure, or: frame, on: displays), usableBounds(around: departure, or: frame, on: screens))
                try AutomationError.require(before == bounds, .readBack(.rect(achieved)))
                arrangement.adopt(peers, at: number)
                arrangement.histories[number, default: WindowHistory(from: departure, in: bounds)].record(achieved, after: departure)
            case (_, _, _): ()
            }
            return achieved
        }
        reconcileFrame((try? scopedElement(target, matching: expected)).flatMap { _ in observed }, of: owned)
        return switch settled {
        case .success(let after): .init(window: drawn, plan: .proven(.value), frame: after, restored: restored)
        case .failure(let failure) where observed == nil && restored == nil: throw failure
        case .failure(let failure): .init(window: drawn, plan: .proven(.unanswered), tried: [.accessibility(failure)], frame: observed, restored: restored)
        }
    }

    func applyArrangement(
        _ request: WindowLayoutAction, at target: ElementReference, among windowRecords: IdentifiedArrayOf<WindowRecord>, motion: ActionStep.WindowMotion, policy: ActionPolicy,
        clock: some Clock<Duration>
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let watch = try AutomationError.catching { try Display.reconfigurations() }
        defer { extendLifetime(watch) }
        let element = try window(target)
        let peers = try AutomationError.require(SessionElement(element), or: stale(target.control))
        let expected = try AutomationError.require(elementReferences.identities[element.rawValue], or: stale(target.control))
        let (number, departure) = try await windowFrame(of: element, among: windowRecords)
        let animation: FrameMotion = motion == .animated ? await .system() : .instant
        let displays = try await Display.settled()
        _ = try window(target, matching: (expected, element))
        arrangement.adopt(peers, at: number)
        let decision = try arrangement.decision(for: request, on: number, departing: departure, among: displays)
        let worker = try AutomationError.catching { try accessibility.worker(for: element.receiver()) }
        let change = await connection.setFrame(
            decision.frame, for: element, windowID: number, through: worker, role: .window, in: displays, accepting: decision.placement, motion: animation, policy: policy.frameWrite, clock: clock)
        let settled = await Result { () async throws(AutomationError) -> CGRect in
            let settled = try change.result.mapError(AutomationError.init).get()
            let screens = try await withTaskCancellationShield { () async throws(AutomationError) in try await Display.settled() }
            _ = try window(target, matching: (expected, element), allowCancelled: true)
            let confirmed = try arrangement.decision(for: request, on: number, departing: departure, among: screens)
            try AutomationError.require(confirmed == decision, .readBack(.rect(settled)))
            arrangement.commit(decision, for: request, on: number, from: departure, to: settled)
            return settled
        }
        let reached = await withTaskCancellationShield { () async -> Result<(number: CGWindowID, frame: CGRect), AutomationError> in
            switch settled {
            case .success(let frame): .success((number, frame))
            case .failure:
                await Result { () async throws(AutomationError) in
                    let records = try AutomationError.catching { try connection.windows() }
                    let current = try await windowFrame(of: element, among: records)
                    _ = try window(target, matching: (expected, element), allowCancelled: true)
                    try AutomationError.require(current.number == number, stale(target.control))
                    return current
                }
            }
        }
        let frame = (try? reached.get())?.frame ?? (try? change.result.get())
        reconcileFrame((try? reached.get())?.frame, of: number)
        let displaced = settled.failure == nil ? await restoreDisplaced(decision.evicted, in: displays, policy: policy) : []
        let failures = [settled.failure, settled.failure == nil ? nil : reached.failure]
        return ActionStep.StepOutcome(
            proof: settled.failure == nil ? .value : .unanswered, frame: frame, route: .accessibility, tried: AutomationError(failures).map { [.accessibility($0)] } ?? [],
            restored: AutomationError([change.restorationFailure.map(AutomationError.init)] + displaced))
    }

    private func restoreDisplaced(_ entries: [StashedWindow<CGWindowID>], in displays: [Display], policy: ActionPolicy) async -> [AutomationError?] {
        await withTaskCancellationShield { await Array(entries.async.map { entry async -> AutomationError? in await self.restore(entry, in: displays, policy: policy) }) }
    }

    private func restore(_ entry: StashedWindow<CGWindowID>, in displays: [Display], policy: ActionPolicy) async -> AutomationError? {
        await AutomationError.failure { () async throws(AutomationError) in
            let held = try AutomationError.require(arrangement.elements[entry.id], or: .notOpen(nearest: nil))
            let element = held.bound(to: accessibility)
            try requireStashed(entry, holding: held)
            let change = await connection.setFrame(entry.restoredFrame, for: element, windowID: entry.id, role: .window, in: displays, policy: policy.frameWrite)
            try requireStashed(entry, holding: held)
            let frame = try change.result.mapError { AutomationError($0).adding([change.restorationFailure.map(AutomationError.init)]) }.get()
            arrangement.stash.remove(id: entry.id)
            reconcileFrame(frame, of: entry.id)
        }
    }

    private func requireStashed(_ entry: StashedWindow<CGWindowID>, holding held: SessionElement) throws(AutomationError) {
        let isStashed = held.isCurrent(in: instance.process) && arrangement.elements[entry.id] == held && arrangement.stash[id: entry.id] == entry
        try AutomationError.require(isStashed, .notOpen(nearest: nil))
    }

    private func windowFrame(of element: Element, among records: IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> (number: CGWindowID, frame: CGRect) {
        let asked = accessibility.currentInstant()
        let (fields, number) = try await AutomationError.catching {
            try await element.access(startingAt: asked) { raw throws(AccessibilityError) in (try raw.attributes([.role, .enabled, .position, .size]).answered(), try raw.drawingWindow(using: records))
            }
        }
        try AutomationError.require(fields.values.role == .window, .absent)
        let isEnabled = try AutomationError.catching { try fields.value(.enabled)?.flag.required() }
        try AutomationError.require(isEnabled != false, .disabled)
        return (try AutomationError.require(number, or: .notOpen(nearest: nil)), try AutomationError.require(fields.values.frame, or: .absent))
    }

    private func usableBounds(around departure: CGRect, or frame: CGRect, on displays: [Display]) -> CGRect {
        (displays.display(holding: departure) ?? displays.home(of: frame))?.usableBounds ?? departure
    }

    private func reconcileFrame(_ frame: CGRect?, of window: CGWindowID?) {
        let index = frame.flatMap { _ in reconciliation.rows.firstIndex { $0.number == window } }
        switch (index, frame) {
        case (let index?, let bounds?): reconciliation.rows[index].frame = bounds
        case (nil, _), (_, nil): ()
        }
    }

    private func window(_ target: ElementReference, matching expected: (id: ElementID, binding: Element)? = nil, allowCancelled: Bool = false) throws(AutomationError) -> Element {
        try AutomationError.require(!closed, .system(.noSuchProcess))
        try AutomationError.require(allowCancelled || !Task.isCancelled, .cancelled)
        try AutomationError.require(target.control.map { ref in open[ref] != nil } != false, stale(target.control))
        return try scopedElement(target, matching: expected).bound(to: accessibility)
    }
}

extension ApplicationSession.ArrangementState {
    func decision(for request: WindowLayoutAction, on number: CGWindowID, departing departure: CGRect, among displays: [Display]) throws(AutomationError) -> Decision {
        let display = try AutomationError.require(displays.display(holding: departure), or: .outsideDisplays)
        let bounds = histories[number]?.initialBounds ?? display.usableBounds
        var history = histories[number] ?? WindowHistory(from: departure, in: bounds)
        history.appliedFrame = departure
        func parked(revealing isRevealed: Bool) throws(AutomationError) -> Decision {
            var entry = try AutomationError.require(stash[id: number], or: .absent)
            entry.isRevealed = isRevealed
            let home = try AutomationError.require(displays.first { $0.id == entry.displayID }, or: .outsideDisplays)
            return Decision(frame: entry.frame(in: home.usableBounds), placement: nil, bounds: home.usableBounds, effect: .stash(entry, evicting: []))
        }
        switch request {
        case .place(let placement): return Decision(frame: placement.frame, placement: placement, bounds: bounds, effect: .record)
        case .undo: return Decision(frame: try AutomationError.require(history.undo(), or: .absent), placement: nil, bounds: bounds, effect: .traverse(isUndo: true))
        case .redo: return Decision(frame: try AutomationError.require(history.redo(), or: .absent), placement: nil, bounds: bounds, effect: .traverse(isUndo: false))
        case .cycle(let id, let placements, let transition):
            let choice = cycles[number, default: CycleProgress()].stepping(id, through: placements, transition: transition == .retainCurrent ? .resumeCurrent : transition)
            let placement = try AutomationError.require(choice.step, or: .absent)
            return Decision(frame: placement.frame, placement: placement, bounds: bounds, effect: .cycle(id: id, occurrence: choice.progress.cursors[id]?.index, transition: transition))
        case .stash(let placement, let requested, let edge, let peek):
            let target = try requested.current(among: displays)
            let entry = StashedWindow(id: number, edge: edge, restoredFrame: placement.frame, displayID: target.id, peekWidth: peek)
            var next = stash
            let evicted = next.stash(entry, in: target.usableBounds)
            return Decision(frame: entry.frame(in: target.usableBounds), placement: nil, bounds: target.usableBounds, effect: .stash(entry, evicting: Array(evicted)))
        case .peek: return try parked(revealing: false)
        case .reveal: return try parked(revealing: true)
        case .restore(let requested):
            let target = try requested?.current(among: displays) ?? display
            let frame = stash[id: number]?.restoredFrame ?? histories[number]?.initialFrame(in: target.usableBounds)
            return Decision(frame: try AutomationError.require(frame, or: .absent), placement: nil, bounds: bounds, effect: .record)
        }
    }

    fileprivate mutating func commit(_ decision: Decision, for request: WindowLayoutAction, on number: CGWindowID, from departure: CGRect, to settled: CGRect) {
        var history = histories[number] ?? WindowHistory(from: departure, in: decision.bounds)
        switch decision.effect {
        case .record: history.record(settled, after: departure)
        case .cycle: history.record(settled, after: departure)
        case .traverse(let isUndo):
            history.appliedFrame = departure
            _ = isUndo ? history.undo() : history.redo()
            history.appliedFrame = settled
        case .stash: ()
        }
        switch (decision.effect, request) {
        case (.stash(let entry, _), _): stash.updateOrAppend(entry)
        case (.cycle(let id, _, let transition), .cycle(_, let placements, _)) where transition != .retainCurrent:
            (cycles[number], histories[number]) = (cycles[number, default: CycleProgress()].stepping(id, through: placements, transition: transition).progress, history)
        case (_, .restore): (_, histories[number]) = (stash.remove(id: number), history)
        case (.record, _), (.traverse, _), (.cycle, _): histories[number] = history
        }
    }
}

extension Display {
    fileprivate func current(among displays: [Self]) throws(AutomationError) -> Self {
        let isAttached = !configuration.hasAttachment || configuration.isCurrentAttachment
        let found = displays.first { display in display.id == id && (configuration.registeredUUID == nil || display.configuration.registeredUUID == configuration.registeredUUID) }
        return try AutomationError.require(isAttached ? found : nil, or: .outsideDisplays)
    }

    fileprivate static func settled() async throws(AutomationError) -> [Self] { try AutomationError.require(await observedScreens()?.displays, or: .unanswered) }
}

extension ActionPolicy { fileprivate var frameWrite: FrameWritePolicy { FrameWritePolicy(readBackTolerance: frameTolerance) } }
