internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Containers
public import CoreGraphics
public import Desktop
internal import Encoding
internal import IdentifiedCollections
internal import Interface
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
    case hide(beyond: Direction, of: Display, restoring: CGRect? = nil, exposing: Double? = nil)
    case reveal(Bool = true)
    case restore(display: Display? = nil)
}

extension ApplicationSession.WindowLayout {
    struct Decision: Equatable, Sendable {
        let frame: CGRect
        var placement: WindowPlacement? = nil
        let layout: ApplicationSession.WindowLayout
        var departure: CGRect? = nil
        var displaced: [EdgeHiddenWindow<CGWindowID>] = []

        func settled(at achieved: CGRect) -> ApplicationSession.WindowLayout { layout.with { $0.history?.record(achieved, after: departure ?? achieved) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    private static let placeRequest = ElementSnapshotRequest(attributes: [.role, .subrole, .enabled, .position, .size, .frame], details: [.settableValue, .window], retryingOmissions: true)

    private var hiddenWindows: IdentifiedArrayOf<EdgeHiddenWindow<CGWindowID>> { IdentifiedArray(layouts.values.compactMap(\.layout.hidden)) { _, latest in latest } }

    func place(
        _ element: Element, for target: ElementReference, at frame: CGRect, among windowRecords: IdentifiedArrayOf<WindowRecord>, policy: ActionPolicy, clock: some Clock<Duration>
    ) async throws(AutomationError) -> ActionStep.PlannedStep {
        let watch = try AutomationError.catching { try Display.reconfigurations() }
        defer { extendLifetime(watch) }
        let held = (id: try AutomationError.require(elementReferences.identities[element.rawValue], or: stale(target.control)), binding: element)
        let read = try await AutomationError.catching { try await element.snapshot(Self.placeRequest) }
        try read.requireInteraction(writing: true)
        let isWindow = read.role == .window
        let owner = SessionElement(element)
        let drawn = try AutomationError.catching { try read.metadata.window.required(or: .missing).get() }
        let projected = isWindow ? drawn.flatMap { number in owner.flatMap { windowRecords.projected(number, receiver: $0.receiver.pid, owner: $0.owner.pid)?.id } } : nil
        let number = try AutomationError.require(isWindow ? projected : drawn, or: .absent)
        let displays = try await Display.settled()
        _ = try window(target, matching: held)
        let change = await setFrame(frame, of: element, in: number, role: read.role, among: displays, policy: policy, clock: clock)
        let owned = element.applicationProcess == instance.process ? projected : nil
        let settled = await Result { () async throws(AutomationError) -> CGRect in
            let achieved = try change.result.get()
            let moved: [CGWindowID: (element: SessionElement, layout: WindowLayout)] =
                switch (owned, owner, change.before ?? read.frame) {
                case (let number?, let owner?, let departure?) where departure != achieved:
                    [number: try await recorded(achieved, leaving: departure, for: frame, on: number, of: owner, at: target, matching: held, among: displays)]
                case _: [:]
                }
            layouts.merge(moved) { _, latest in latest }
            return achieved
        }
        let isCurrent = (try? window(target, matching: held, allowCancelled: true)) != nil
        reconciliation.setFrame(isCurrent ? change.observed : nil, of: owned)
        return switch settled {
        case .success(let after): .init(window: drawn, plan: .proven(.value), frame: after, restored: change.restored)
        case .failure(let failure) where change.observed == nil && change.restored == nil: throw failure
        case .failure(let failure): .init(window: drawn, plan: .proven(.unanswered), tried: [.accessibility(failure)], frame: change.observed, restored: change.restored)
        }
    }

    func arrange(
        _ request: WindowLayoutAction, at target: ElementReference, among windowRecords: IdentifiedArrayOf<WindowRecord>, motion: FrameMotion, policy: ActionPolicy, clock: some Clock<Duration>
    ) async throws(AutomationError) -> ActionStep.StepOutcome {
        let watch = try AutomationError.catching { try Display.reconfigurations() }
        defer { extendLifetime(watch) }
        let element = try window(target)
        let owner = try AutomationError.require(SessionElement(element), or: stale(target.control))
        let held = (id: try AutomationError.require(elementReferences.identities[element.rawValue], or: stale(target.control)), binding: element)
        let (number, departure) = try await windowFrame(of: element, among: windowRecords)
        let displays = try await Display.settled()
        _ = try window(target, matching: held)
        let layout = layout(of: owner, at: number)
        func decide(among displays: [Display]) throws(AutomationError) -> WindowLayout.Decision {
            try layout.decision(for: request, on: number, departing: departure, among: displays, hiding: hiddenWindows, policy: policy.edgeHiding)
        }
        let decision = try decide(among: displays)
        let change = await setFrame(decision.frame, of: element, in: number, role: .window, among: displays, accepting: decision.placement, motion: motion, policy: policy, clock: clock)
        let settled = await Result { () async throws(AutomationError) -> CGRect in
            let achieved = try change.result.get()
            let screens = try await displays.requireCurrent(around: departure, to: decision.frame)
            _ = try window(target, matching: held, allowCancelled: true)
            let confirmed = try decide(among: screens)
            try AutomationError.require(confirmed == decision && change.before == departure && self.layout(of: owner, at: number) == layout, .readBack(.rect(achieved)))
            layouts[number] = (owner, decision.settled(at: achieved))
            return achieved
        }
        let reached = await withTaskCancellationShield { () async -> Result<CGRect, AutomationError> in
            switch settled {
            case .success: settled
            case .failure:
                await Result { () async throws(AutomationError) in
                    let current = try await windowFrame(of: element, among: AutomationError.catching { try connection.windows() })
                    _ = try window(target, matching: held, allowCancelled: true)
                    try AutomationError.require(current.number == number, stale(target.control))
                    return current.frame
                }
            }
        }
        reconciliation.setFrame(reached.success, of: number)
        let isSettled = settled.failure == nil
        let displaced = isSettled ? decision.displaced : []
        let restorations: [AutomationError?] = await withTaskCancellationShield { await Array(displaced.async.map { entry in await self.restore(entry, policy: policy, clock: clock) }) }
        let failures: [AutomationError?] = [settled.failure, reached.failure]
        let tried = AutomationError(failures).map(ActionStep.StepOutcome.Attempt.accessibility)
        let restored: [AutomationError?] = [change.restored] + restorations
        return ActionStep.StepOutcome(
            proof: isSettled ? .value : .unanswered, frame: reached.success ?? change.observed, route: .accessibility, tried: [tried].compactMap(\.self), restored: AutomationError(restored))
    }

    private func restore(_ entry: EdgeHiddenWindow<CGWindowID>, policy: ActionPolicy, clock: some Clock<Duration>) async -> AutomationError? {
        await AutomationError.failure { () async throws(AutomationError) in
            let owner = try AutomationError.require(layouts[entry.id], or: .notOpen(nearest: nil)).element
            let element = owner.bound(to: accessibility)
            try requireHidden(entry, holding: owner)
            let current = try await windowFrame(of: element, among: AutomationError.catching { try connection.windows() })
            let displays = try await Display.settled()
            try AutomationError.require(current.number == entry.id, .notOpen(nearest: nil))
            try requireHidden(entry, holding: owner)
            let change = await setFrame(entry.restoredFrame, of: element, in: entry.id, role: .window, among: displays, policy: policy, clock: clock)
            let failure = AutomationError.failure { () throws(AutomationError) in
                try requireHidden(entry, holding: owner)
                reconciliation.setFrame(change.observed, of: entry.id)
                _ = try change.result.get()
                layouts[entry.id]?.layout.hidden = nil
            }
            try AutomationError([failure, change.restored])?.raise()
        }
    }

    private func requireHidden(_ entry: EdgeHiddenWindow<CGWindowID>, holding owner: SessionElement) throws(AutomationError) {
        try AutomationError.require(!closed && layout(of: owner, at: entry.id).hidden == entry, .notOpen(nearest: nil))
        let isCurrent = owner.isCurrent(in: instance.process)
        layouts = isCurrent ? layouts : layouts.filter { number, _ in number != entry.id }
        try AutomationError.require(isCurrent, .notOpen(nearest: nil))
    }

    private func layout(of owner: SessionElement, at number: CGWindowID) -> WindowLayout { layouts[number].flatMap { held in held.element == owner ? held.layout : nil } ?? WindowLayout() }

    private func recorded(
        _ achieved: CGRect, leaving departure: CGRect, for requested: CGRect, on number: CGWindowID, of owner: SessionElement, at target: ElementReference,
        matching held: (id: ElementID, binding: Element), among displays: [Display]
    ) async throws(AutomationError) -> (element: SessionElement, layout: WindowLayout) {
        _ = try await displays.requireCurrent(around: departure, to: requested)
        _ = try window(target, matching: held, allowCancelled: true)
        let bounds = try AutomationError.require(displays.display(holding: departure) ?? displays.home(of: requested), or: .outsideDisplays).usableBounds
        return (owner, layout(of: owner, at: number).with { $0.history = ($0.history ?? WindowHistory(from: departure, in: bounds)).recording(achieved, after: departure) })
    }

    private func setFrame(
        _ frame: CGRect, of element: Element, in number: CGWindowID, role: NSAccessibility.Role?, among displays: [Display], accepting placement: WindowPlacement? = nil,
        motion: FrameMotion = .instant, policy: ActionPolicy, clock: some Clock<Duration>
    ) async -> (before: CGRect?, result: Result<CGRect, AutomationError>, observed: CGRect?, restored: AutomationError?) {
        let change = await connection.setFrame(frame, for: element, windowID: number, role: role, in: displays, accepting: placement, motion: motion, policy: policy.frameWrite, clock: clock)
        return (change.before, change.result.mapError(AutomationError.init), change.observedFrame, change.restorationFailure.map(AutomationError.init))
    }

    private func windowFrame(of element: Element, among records: IdentifiedArrayOf<WindowRecord>) async throws(AutomationError) -> (number: CGWindowID, frame: CGRect) {
        let (role, isEnabled, frame, number) = try await AutomationError.catching {
            try await element.access { raw throws(AccessibilityError) in
                let fields = try raw.attributes([.role, .enabled, .position, .size, .frame]).answered()
                let sized = try (fields.value(.position), fields.value(.size))
                let frame = try sized.0 == nil || sized.1 == nil ? fields.value(.frame).required().scalar?[case: \.rect] : fields.values.frame
                return (fields.values.role, try fields.value(.enabled)?.flag.required(), frame, try raw.drawingWindow(using: records))
            }
        }
        try AutomationError.require(role == .window, .absent)
        try AutomationError.require(isEnabled != false, .disabled)
        return (try AutomationError.require(number, or: .notOpen(nearest: nil)), try AutomationError.require(frame?.finiteNonEmpty, or: .absent))
    }

    private func window(_ target: ElementReference, matching expected: (id: ElementID, binding: Element)? = nil, allowCancelled: Bool = false) throws(AutomationError) -> Element {
        try AutomationError.require(!closed, .system(.noSuchProcess))
        try AutomationError.require(allowCancelled || !Task.isCancelled, .cancelled)
        try AutomationError.require(target.control.map { ref in open[ref] != nil } != false, stale(target.control))
        return try scopedElement(target, matching: expected).bound(to: accessibility)
    }
}

extension ApplicationSession.WindowLayout {
    func decision(
        for request: WindowLayoutAction, on number: CGWindowID, departing departure: CGRect, among displays: [Display], hiding others: IdentifiedArrayOf<EdgeHiddenWindow<CGWindowID>> = [],
        policy: EdgeHidePolicy = .init()
    ) throws(AutomationError) -> Decision {
        let display = try AutomationError.require(displays.display(holding: departure), or: .outsideDisplays)
        var current = history ?? WindowHistory(from: departure, in: display.usableBounds)
        current.appliedFrame = departure
        func revisiting(_ frame: CGRect?, in history: WindowHistory) throws(AutomationError) -> Decision {
            Decision(frame: try AutomationError.require(frame, or: .absent), layout: with { $0.history = history })
        }
        switch request {
        case .place(let placement): return Decision(frame: placement.frame, placement: placement, layout: with { $0.history = current }, departure: departure)
        case .undo: return try revisiting(current.undo(), in: current)
        case .redo: return try revisiting(current.redo(), in: current)
        case .cycle(let id, let placements, let transition):
            let choice = cycle.stepping(id, through: placements, transition: transition)
            let placement = try AutomationError.require(choice.step, or: .absent)
            return Decision(frame: placement.frame, placement: placement, layout: with { ($0.history, $0.cycle) = (current, choice.progress) }, departure: departure)
        case .hide(let edge, let requested, let restored, let extent):
            let target = try requested.current(among: displays)
            let neighbors = displays.filter { $0.id != target.id }.map(\.bounds)
            let entry = EdgeHiddenWindow(id: number, edge: edge, restoredFrame: restored ?? departure, displayID: target.id, exposedExtent: extent).avoiding(
                neighbors, in: target.usableBounds, policy: policy)
            var hidden = others
            let displaced = hidden.hide(entry, in: target.usableBounds, policy: policy)
            return Decision(frame: entry.frame(in: target.usableBounds, policy: policy), layout: with { $0.hidden = entry }, displaced: Array(displaced))
        case .reveal(let isRevealed):
            var entry = try AutomationError.require(hidden, or: .absent)
            entry.isRevealed = isRevealed
            let home = try AutomationError.require(displays.first { $0.id == entry.displayID }, or: .outsideDisplays)
            return Decision(frame: entry.frame(in: home.usableBounds, policy: policy), layout: with { [entry] in $0.hidden = entry })
        case .restore(let requested):
            let target = try requested.map { chosen throws(AutomationError) in try chosen.current(among: displays) } ?? display
            let frame = try AutomationError.require(hidden?.restoredFrame ?? history?.initialFrame(in: target.usableBounds), or: .absent)
            return Decision(frame: frame, layout: with { ($0.history, $0.hidden) = (current, nil) }, departure: departure)
        }
    }
}

extension WindowHistory {
    fileprivate consuming func recording(_ frame: CGRect, after previous: CGRect) -> Self {
        record(frame, after: previous)
        return self
    }
}

extension Display {
    fileprivate func current(among displays: [Self]) throws(AutomationError) -> Self {
        let found = displays.first { display in display.id == id && (configuration.registeredUUID == nil || display.configuration.registeredUUID == configuration.registeredUUID) }
        return try AutomationError.require(configuration.isRetired ? nil : found, or: .outsideDisplays)
    }

    fileprivate static func settled() async throws(AutomationError) -> [Self] { try AutomationError.require(await observedScreens()?.displays, or: .unanswered) }
}

extension Array where Element == Display {
    fileprivate func requireCurrent(around departure: CGRect, to target: CGRect) async throws(AutomationError) -> Self {
        let screens = try await withTaskCancellationShield { () async throws(AutomationError) in try await Display.settled() }
        try [display(holding: departure), display(holding: target)].compactMap(\.self).forEach { previous throws(AutomationError) in
            try AutomationError.require(previous.current(among: screens).usableBounds == previous.usableBounds, .outsideDisplays)
        }
        return screens
    }
}
