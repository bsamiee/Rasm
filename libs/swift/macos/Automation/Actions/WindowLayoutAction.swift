internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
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

extension ApplicationSession.ArrangementState {
    struct Decision: Equatable, Sendable {
        enum Effect: Equatable, Sendable {
            case record
            case traverse(WindowHistory)
            case cycle(id: String, occurrence: Int?, transition: CycleTransition)
            case stash(StashedWindow<CGWindowID>, evicting: [StashedWindow<CGWindowID>])
        }

        let frame: CGRect
        let placement: WindowPlacement?
        let bounds: CGRect
        let effect: Effect
        var progress: CycleProgress<String, WindowPlacement, Never>?
        var priorCursor: CycleProgress<String, WindowPlacement, Never>.Cursor?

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
    private static let placeRequest = ElementSnapshotRequest(
        attributes: [.role, .subrole, .enabled, .position, .size, Element.Names().frame.name], details: [.settableValue, .window], retryingOmissions: true)

    func place(
        _ element: Element, for target: ElementReference, at frame: CGRect, among windowRecords: IdentifiedArrayOf<WindowRecord>, policy: ActionPolicy, clock: some Clock<Duration>
    ) async throws(AutomationError) -> ActionStep.PlannedStep {
        let watch = try AutomationError.catching { try Display.reconfigurations() }
        defer { extendLifetime(watch) }
        let expected = try AutomationError.require(elementReferences.identities[element.rawValue], or: stale(target.control))
        let read = try await AutomationError.catching { try await element.snapshot(Self.placeRequest) }
        try read.requireInteraction(writing: true)
        let peers = SessionElement(element)
        let drawn = try AutomationError.catching { try read.metadata.window.required(or: .missing).get() }
        let window = read.role == .window ? drawn.flatMap { number in peers.flatMap { windowRecords.projected(number, receiver: $0.receiver.pid, owner: $0.owner.pid)?.id } } : nil
        let number = try AutomationError.require(read.role == .window ? window : drawn, or: .absent)
        let displays = try await Display.settled()
        _ = try self.window(target, matching: (expected, element))
        let worker = try AutomationError.catching { try accessibility.worker(for: element.receiver()) }
        let change = await connection.setFrame(frame, for: element, windowID: number, through: worker, role: read.role, in: displays, policy: policy.frameWrite, clock: clock)
        let restored = change.restorationFailure.map(AutomationError.init)
        let observed = change.observedFrame
        let owned = element.applicationProcess == instance.process ? window : nil
        let settled = await Result { () async throws(AutomationError) -> CGRect in
            let achieved = try change.result.mapError(AutomationError.init).get()
            switch (owned, peers, change.before ?? read.frame) {
            case (let number?, let peers?, let departure?) where departure != achieved:
                let screens = try await withTaskCancellationShield { () async throws(AutomationError) in try await Display.settled() }
                _ = try self.window(target, matching: (expected, element), allowCancelled: true)
                try displays.requireCurrent(around: departure, to: frame, among: screens)
                let bounds = try AutomationError.require(displays.display(holding: departure) ?? displays.home(of: frame), or: .outsideDisplays).usableBounds
                arrangement.adopt(peers, at: number)
                arrangement.histories[number, default: WindowHistory(from: departure, in: bounds)].record(achieved, after: departure)
            case (_, _, _): ()
            }
            return achieved
        }
        reconcileFrame((try? self.window(target, matching: (expected, element), allowCancelled: true)).flatMap { _ in observed }, of: owned)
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
        let decision = try arrangement.decision(for: request, on: number, departing: departure, among: displays, policy: policy.stash)
        let history = arrangement.histories[number]
        let parked = arrangement.stash[id: number]
        let worker = try AutomationError.catching { try accessibility.worker(for: element.receiver()) }
        let change = await connection.setFrame(
            decision.frame, for: element, windowID: number, through: worker, role: .window, in: displays, accepting: decision.placement, motion: animation, policy: policy.frameWrite, clock: clock)
        let settled = await Result { () async throws(AutomationError) -> CGRect in
            let settled = try change.result.mapError(AutomationError.init).get()
            let screens = try await withTaskCancellationShield { () async throws(AutomationError) in try await Display.settled() }
            _ = try window(target, matching: (expected, element), allowCancelled: true)
            try displays.requireCurrent(around: departure, to: decision.frame, among: screens)
            let confirmed = try arrangement.decision(for: request, on: number, departing: departure, among: screens, policy: policy.stash)
            try AutomationError.require(
                confirmed == decision && change.before == departure && arrangement.elements[number] == peers && arrangement.histories[number] == history && arrangement.stash[id: number] == parked,
                .readBack(.rect(settled)))
            arrangement.commit(decision, for: request, on: number, from: departure, to: settled)
            return settled
        }
        let reached = await withTaskCancellationShield { () async -> Result<CGRect, AutomationError> in
            switch settled {
            case .success: settled
            case .failure:
                await Result { () async throws(AutomationError) in
                    let records = try AutomationError.catching { try connection.windows() }
                    let current = try await windowFrame(of: element, among: records)
                    _ = try window(target, matching: (expected, element), allowCancelled: true)
                    try AutomationError.require(current.number == number, stale(target.control))
                    return current.frame
                }
            }
        }
        let frame = reached.success ?? change.observedFrame
        reconcileFrame(reached.success, of: number)
        let displaced = await withTaskCancellationShield {
            await Array((settled.failure == nil ? decision.evicted : []).async.map { entry in await self.restore(entry, policy: policy, clock: clock) })
        }
        let failures = [settled.failure, reached.failure]
        return ActionStep.StepOutcome(
            proof: settled.failure == nil ? .value : .unanswered, frame: frame, route: .accessibility, tried: AutomationError(failures).map { [.accessibility($0)] } ?? [],
            restored: AutomationError([change.restorationFailure.map(AutomationError.init)] + displaced))
    }

    private func restore(_ entry: StashedWindow<CGWindowID>, policy: ActionPolicy, clock: some Clock<Duration>) async -> AutomationError? {
        await AutomationError.failure { () async throws(AutomationError) in
            let held = try AutomationError.require(arrangement.elements[entry.id], or: .notOpen(nearest: nil))
            let element = held.bound(to: accessibility)
            try requireStashed(entry, holding: held)
            let records = try AutomationError.catching { try connection.windows() }
            let current = try await windowFrame(of: element, among: records)
            let displays = try await Display.settled()
            try AutomationError.require(current.number == entry.id, .notOpen(nearest: nil))
            try requireStashed(entry, holding: held)
            let worker = try AutomationError.catching { try accessibility.worker(for: element.receiver()) }
            let change = await connection.setFrame(entry.restoredFrame, for: element, windowID: entry.id, through: worker, role: .window, in: displays, policy: policy.frameWrite, clock: clock)
            let failure = AutomationError.failure { () throws(AutomationError) in
                try requireStashed(entry, holding: held)
                reconcileFrame(change.observedFrame, of: entry.id)
                _ = try change.result.mapError(AutomationError.init).get()
                arrangement.stash.remove(id: entry.id)
            }
            try AutomationError([failure, change.restorationFailure.map(AutomationError.init)])?.raise()
        }
    }

    private func requireStashed(_ entry: StashedWindow<CGWindowID>, holding held: SessionElement) throws(AutomationError) {
        try AutomationError.require(!closed && arrangement.elements[entry.id] == held && arrangement.stash[id: entry.id] == entry, .notOpen(nearest: nil))
        do throws(AutomationError) { try AutomationError.require(held.isCurrent(in: instance.process), .notOpen(nearest: nil)) } catch {
            arrangement.remove(entry.id)
            throw error
        }
    }

    private func windowFrame(of element: Element, among records: IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> (number: CGWindowID, frame: CGRect) {
        let (fields, number) = try await AutomationError.catching {
            try await element.access { raw throws(AccessibilityError) in
                (try raw.attributes([.role, .enabled, .position, .size, Element.Names().frame.name]).answered(), try raw.drawingWindow(using: records))
            }
        }
        let role = try AutomationError.catching { try fields.value(.role).map { value throws(AccessibilityError) in try NSAccessibility.Role(rawValue: value.string.required()) } }
        try AutomationError.require(role == .window, .absent)
        let enabled = try AutomationError.catching { try fields.value(.enabled)?.flag.required() }
        try AutomationError.require(enabled != false, .disabled)
        let frame = try AutomationError.catching {
            let origin = try fields.value(.position)?.geometry.point.required()
            let size = try fields.value(.size)?.geometry.size.required()
            return switch (origin, size) {
            case (let origin?, let size?) where size.isPositiveFinite: CGRect(origin: origin, size: size)
            default: try fields.value(Element.Names().frame.name).required().rect.required()
            }
        }
        try AutomationError.require(frame.isFiniteNonEmpty, .absent)
        return (try AutomationError.require(number, or: .notOpen(nearest: nil)), frame)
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
    func decision(for request: WindowLayoutAction, on number: CGWindowID, departing departure: CGRect, among displays: [Display], policy: StashPolicy = .init()) throws(AutomationError) -> Decision {
        let display = try AutomationError.require(displays.display(holding: departure), or: .outsideDisplays)
        let bounds = histories[number]?.initialBounds ?? display.usableBounds
        var history = histories[number] ?? WindowHistory(from: departure, in: bounds)
        history.appliedFrame = departure
        func parked(revealing isRevealed: Bool) throws(AutomationError) -> Decision {
            var entry = try AutomationError.require(stash[id: number], or: .absent)
            entry.isRevealed = isRevealed
            let home = try AutomationError.require(displays.first { $0.id == entry.displayID }, or: .outsideDisplays)
            return Decision(frame: entry.frame(in: home.usableBounds, policy: policy), placement: nil, bounds: home.usableBounds, effect: .stash(entry, evicting: []))
        }
        switch request {
        case .place(let placement): return Decision(frame: placement.frame, placement: placement, bounds: bounds, effect: .record)
        case .undo: return Decision(frame: try AutomationError.require(history.undo(), or: .absent), placement: nil, bounds: bounds, effect: .traverse(history))
        case .redo: return Decision(frame: try AutomationError.require(history.redo(), or: .absent), placement: nil, bounds: bounds, effect: .traverse(history))
        case .cycle(let id, let placements, let transition):
            let saved = cycles[number, default: CycleProgress()]
            let choice = saved.stepping(id, through: placements, transition: transition == .retainCurrent ? .resumeCurrent : transition)
            let placement = try AutomationError.require(choice.step, or: .absent)
            return Decision(
                frame: placement.frame, placement: placement, bounds: bounds, effect: .cycle(id: id, occurrence: choice.progress.cursors[id]?.index, transition: transition),
                progress: transition == .retainCurrent ? nil : choice.progress, priorCursor: saved.cursors[id])
        case .stash(let placement, let requested, let edge, let peek):
            let target = try requested.current(among: displays)
            let entry = StashedWindow(id: number, edge: edge, restoredFrame: placement.frame, displayID: target.id, peekWidth: peek)
            var next = stash
            let evicted = next.stash(entry, in: target.usableBounds, policy: policy)
            return Decision(frame: entry.frame(in: target.usableBounds, policy: policy), placement: nil, bounds: target.usableBounds, effect: .stash(entry, evicting: Array(evicted)))
        case .peek: return try parked(revealing: false)
        case .reveal: return try parked(revealing: true)
        case .restore(let requested):
            let target = try requested?.current(among: displays) ?? display
            let frame = stash[id: number]?.restoredFrame ?? histories[number]?.initialFrame(in: target.usableBounds)
            return Decision(frame: try AutomationError.require(frame, or: .absent), placement: nil, bounds: bounds, effect: .record)
        }
    }

    fileprivate mutating func commit(_ decision: Decision, for request: WindowLayoutAction, on number: CGWindowID, from departure: CGRect, to settled: CGRect) {
        switch decision.effect {
        case .stash(let entry, _): stash.updateOrAppend(entry)
        case .traverse(var history):
            history.appliedFrame = settled
            histories[number] = history
        case .record, .cycle:
            histories[number, default: WindowHistory(from: departure, in: decision.bounds)].record(settled, after: departure)
            switch (request, decision.progress) {
            case (.restore, _): stash.remove(id: number)
            case (.cycle, let progress?): cycles[number] = progress
            default: ()
            }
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

extension Array where Element == Display {
    fileprivate func requireCurrent(around departure: CGRect, to target: CGRect, among screens: [Display]) throws(AutomationError) {
        try [display(holding: departure), display(holding: target)].compactMap(\.self).forEach { previous throws(AutomationError) in
            let current = try previous.current(among: screens)
            try AutomationError.require(previous.usableBounds == current.usableBounds, .outsideDisplays)
        }
    }
}
