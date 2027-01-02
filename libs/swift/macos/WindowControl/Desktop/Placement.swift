internal import AccessibilityControl
internal import Algorithms
internal import Applications
internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum FrameHistoryPolicy: Sendable {
    case record
    case recordFrom([WindowSnapshot.ID: CGRect], on: Display?)
    case skip

    fileprivate func origin(of window: WindowSnapshot) -> (frame: CGRect, display: Display?)? {
        switch self {
        case .record: (window.frame, nil)
        case .recordFrom(let origins, let display): origins[window.id].map { ($0, display) }
        case .skip: nil
        }
    }
}

struct CommandSelection: Equatable, Sendable {
    let command: WindowCommand
    let progress: CycleProgress<String, WindowCommand, UUID>
    var advances = false
}

extension CommandSelection {
    init?(
        _ command: WindowCommand, shiftHeld: Bool, ring: Int = 0, cycling transition: CycleTransition = .resumeCurrent, origin: UUID? = nil,
        from progress: CycleProgress<String, WindowCommand, UUID> = .init()
    ) {
        let (command, shiftHeld, _) = command.selecting(shiftHeld: shiftHeld)
        switch command {
        case .cycle(let id, let steps, let reverses):
            let turn: CycleTransition = ring > 0 ? .restart : reverses && shiftHeld ? .reverse : transition
            let reached = progress.stepping(id, through: steps, transition: turn, origin: origin, restartIndex: ring)
            switch reached.step {
            case let step?:
                self.init(step, shiftHeld: shiftHeld && !reverses, cycling: transition == .resumeCurrent ? transition : .advance, from: reached.progress)
                advances = true
            case nil: return nil
            }
        case .focus, .place, .tile, .strip, .arrange, .switcher, .zones, .workspace, .display, .space, .moveToSpace, .system, .hideAtEdge, .restoreFromEdge, .paired:
            self.init(command: command, progress: progress)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [COMMANDS]

    mutating func execute(_ command: WindowCommand, on window: WindowSnapshot?, shiftHeld: Bool = false, sequenceOrigin: UUID? = nil, cycling: CycleTransition = .advance) -> [DesktopEffect] {
        let isEligible = window != nil || !command.requiresTargetWindow(shiftHeld: shiftHeld)
        let choice = isEligible ? CommandSelection(command, shiftHeld: shiftHeld, cycling: cycling, origin: sequenceOrigin, from: cycles[window?.id, default: .init()]) : nil
        return choice.map { choice in perform(choice, on: window) } ?? []
    }

    mutating func execute(_ command: WindowCommand, on target: WindowTarget, resolved: [WindowSnapshot], shiftHeld: Bool) -> [DesktopEffect] {
        let recipients = resolved.isEmpty ? [resolveWindow(for: target)] : resolved.map(current)
        return switch (command.selecting(shiftHeld: shiftHeld).command, target) {
        case (.arrange(let arrangement), .windows(let ids)): arrange(arrangement, around: recipients.lazy.compactMap(\.self).first, among: ids)
        case (_, _): recipients.flatMap { window in execute(command, on: window, shiftHeld: shiftHeld) }.joiningFrameWrites
        }
    }

    mutating func perform(_ choice: CommandSelection, on window: WindowSnapshot?) -> [DesktopEffect] {
        cycles[window?.id] = choice.progress
        return perform(choice.command, on: window)
    }

    private mutating func perform(_ command: WindowCommand, on window: WindowSnapshot?) -> [DesktopEffect] {
        switch command {
        case .focus(let raises): focus(window?.id, pointerRaises: raises)
        case .place(.undo):
            window.map { window in
                let frame = managed[window.id]?.history?.undo()
                return written([frame.flatMap { move(window.id, to: $0) }])
            } ?? []
        case .place(let placement):
            window.flatMap { window in display(for: window).flatMap { display in solution(for: placement, window: window, on: display).map { place(window, using: $0, on: display) } } } ?? []
        case .tile(let command): tile(command, on: window)
        case .strip(let command): editStrip(command, on: window)
        case .arrange(let arrangement): arrange(arrangement, around: window)
        case .switcher(.move(let direction)): stepSwitcher(direction)
        case .switcher(.perform(let command)): performSwitcherAction(command)
        case .switcher(.open(let slot)): openSwitcher(slot: slot)
        case .zones(let command): perform(command)
        case .workspace(let command): perform(command, on: window)
        case .display(let selector): window.map { window in moveToDisplay(window, selector) } ?? []
        case .space(let selector): selector.nativeTarget(in: self).map { target in switchNativeSpace(target) } ?? []
        case .moveToSpace(let selector):
            window.flatMap { window in
                display(id: window.displayID).flatMap { display in selector.nativeTarget(in: self, for: window).map { target in [.moveToSpace(window: window, display: display, target: target)] } }
            } ?? []
        case .system(.minimizeOthers):
            window.map { window in
                projectedWindows { other in other.id != window.id && other.spaceID == window.spaceID && edgeHidden[id: other.id] == nil && !other.isFullscreen }.map { other in
                    .performSystemCommand(window: other, command: .minimize)
                }
            } ?? []
        case .system(let system): window.map { window in [.performSystemCommand(window: window, command: system)] } ?? []
        case .hideAtEdge(let edge, let selector):
            window.map { window in hideAtEdge(window, at: edge, on: selector.flatMap { selector in display(for: window).flatMap { origin in display(selector, from: origin) } }?.id) } ?? []
        case .restoreFromEdge(let edge, let selector): restoreFromEdge(edge, on: selector.flatMap { selector in activeDisplay.flatMap { origin in display(selector, from: origin) } }?.id)
        case .cycle, .paired: []
        }
    }

    private mutating func moveToDisplay(_ window: WindowSnapshot, _ selector: DisplaySelector) -> [DesktopEffect] {
        display(for: window).flatMap { current in
            display(selector, from: current).flatMap { target in
                target.id == current.id
                    ? nil : placement(of: .proportional(from: current.paddedBounds(using: policy.padding)), for: window, on: target).map { moved in place(window.id, at: moved, on: target) }
            }
        } ?? []
    }

    private func display(_ selector: DisplaySelector, from origin: Display) -> Display? {
        displays.display(selector, from: origin.id, order: policy.displayOrder, wraps: policy.wrapDisplays, minimumAlignment: policy.minimumDisplayAlignment)
    }

    private mutating func switchNativeSpace(_ target: NativeSpaceTarget) -> [DesktopEffect] {
        pendingActivation = nil
        return [.switchNativeSpace(target)]
    }

    private mutating func arrange(_ arrangement: WindowArrangement, around anchor: WindowSnapshot?, among ids: OrderedSet<WindowSnapshot.ID>? = nil) -> [DesktopEffect] {
        switch (anchor.flatMap { window in display(for: window) } ?? activeDisplay, anchor?.spaceID ?? activeSpaceID) {
        case (let display?, let space?):
            let neighbors = neighbors(on: display, in: space)
            let members = ids.map { ids in ids.compactMap { id in neighbors.first { window in window.id == id } } } ?? neighbors
            return commitFrames(
                arrangement.frames(
                    of: members.map { window in (id: window.id, frame: window.frame) }, in: display.paddedBounds(using: policy.padding), gap: policy.padding.windowGap,
                    minimumSize: { _ in policy.minimumWindowSize }), on: display)
        case (nil, _), (_, nil): return []
        }
    }

    func command(boundTo event: DesktopEvent) -> WindowCommand? {
        event[case: \.input]?.keyPress(in: bindings, windows: windows).flatMap { link, target in
            CommandSelection(link.command, shiftHeld: link.trigger.modifiers.contains(.shift), cycling: .resumeCurrent, origin: link.sequenceOriginID, from: cycles[target?.id, default: .init()])?
                .command
        }
    }

    // --- [PLACEMENT]

    mutating func place(_ preview: WindowController.Preview) -> [DesktopEffect] { current(preview.window).map { place($0, using: preview.solution, on: preview.display) } ?? [] }

    private mutating func place(_ window: WindowSnapshot, using solution: WindowController.Preview.Solution, on display: Display) -> [DesktopEffect] {
        switch solution {
        case .placement(let placement): place(window.id, at: placement, on: display)
        case .zones(let selection, let frame): snap(window, into: (selection, frame))
        }
    }

    func solution(for command: WindowCommand.Placement, window: WindowSnapshot, on display: Display) -> WindowController.Preview.Solution? {
        switch command {
        case .frame(let action, _): return placement(of: action, for: window, on: display).map(WindowController.Preview.Solution.placement)
        case .grid(let cell, let overrides, let margins, let gaps):
            var padding = policy.padding
            padding.outer = margins ?? padding.outer
            let region = (overrides[display.uuid] ?? cell).region
            return display.paddedBounds(using: padding).finiteNonEmpty.map { bounds in .placement(WindowPlacement(region: region, in: bounds, gaps: gaps ?? PaddingInsets(padding.windowGap))) }
        case .initial: return managed[window.id]?.history?.initialFrame(in: display.usableBounds).map { frame in .placement(WindowPlacement(frame: frame, bounds: display.usableBounds)) }
        case .zone(let index): return selectZones(on: display) { _, _ in [index] }.map { selection, frame in .zones(selection, frame) }
        case .zoneSpan(let start, let end): return selectZones(on: display) { zones, _ in zones.combinedZoneRange(from: start, to: end) }.map { selection, frame in .zones(selection, frame) }
        case .undo: return nil
        }
    }

    func placement(of action: WindowAction, for window: WindowSnapshot, on display: Display) -> WindowPlacement? {
        let space = display.id == window.displayID ? window.spaceID : surfaceKey(for: display).spaceID
        let placed: WindowAction = action == .fill(avoiding: []) ? .fill(avoiding: neighbors(on: display, in: space).filter { other in other.id != window.id }.map(\.frame)) : action
        return WindowPlacement(
            placed, on: display, current: window.frame, initial: managed[window.id]?.history?.initialFrame(in: display.usableBounds), padding: policy.padding, minimumSize: policy.minimumWindowSize)
    }

    mutating func place(_ id: WindowSnapshot.ID, at placement: WindowPlacement, on display: Display, history: FrameHistoryPolicy = .record) -> [DesktopEffect] {
        written([move(id, to: placement.frame, on: display, history: history, placement: placement)])
    }

    private func neighbors(on display: Display, in space: Tagged<Space, UInt64>) -> [WindowSnapshot] {
        projectedWindows { window in window.displayID == display.id && window.spaceID == space && !window.isFullscreen && edgeHidden[id: window.id] == nil }
    }

    // --- [FRAMES]

    mutating func commitFrames(
        _ frames: [WindowSnapshot.ID: CGRect], on display: Display? = nil, history: FrameHistoryPolicy = .record, reasserting forced: Set<WindowSnapshot.ID> = [],
        accepting fit: (WindowSnapshot.ID, CGRect) -> WindowPlacement? = { _, _ in nil }
    ) -> [DesktopEffect] {
        written(frames.sorted { lhs, rhs in lhs.key < rhs.key }.map { id, frame in move(id, to: frame, on: display, history: history, placement: fit(id, frame), reasserting: forced.contains(id)) })
    }

    mutating func move(
        _ id: WindowSnapshot.ID, to frame: CGRect, on display: Display? = nil, space: Tagged<Space, UInt64>? = nil, animates: Bool = true, history: FrameHistoryPolicy = .skip,
        placement: WindowPlacement? = nil, reasserting: Bool = false
    ) -> FrameWriteRequest? {
        (frame.isFiniteNonEmpty ? windows[id] : nil).flatMap { window -> FrameWriteRequest? in
            let writes = frame != window.frame || reasserting || (display?.id ?? window.displayID) != window.displayID
            let displaced = writes ? pendingWorkspacePlacement?.writes[id.rawValue] : nil
            let original = displaced.flatMap { write in window.isSameOccupant(as: write.window) ? write.window : nil } ?? window
            settleWorkspacePlacement(displaced, accepted: false)
            let target = display ?? (frame == original.frame ? nil : displays.display(holding: frame, preferring: original.displayID))
            let origin = history.origin(of: original)
            saveFrameHistory(frame, after: origin?.frame, for: original, on: origin?.display)
            windows[id] = positioning(window, at: frame, on: target, in: space, from: original)
            managed[id]?.pendingZones = nil
            return writes
                ? FrameWriteRequest(
                    windowID: id.rawValue, pid: window.pid, targetFrame: frame, ownerConnection: window.ownerConnection ?? 0, animates: animates, placement: placement, expectedProcess: window.process)
                : nil
        }
    }

    mutating func saveFrameHistory(_ frame: CGRect, after origin: CGRect?, for window: WindowSnapshot, on source: Display? = nil) {
        managed[window.id] = recordingFrame(frame, after: origin, for: window, on: source)
    }

    func recordingFrame(_ frame: CGRect, after origin: CGRect?, for window: WindowSnapshot, on source: Display? = nil) -> ManagedWindow {
        let held = managed[window.id] ?? ManagedWindow()
        let recorded = origin.flatMap { origin in origin == frame ? nil : origin }.flatMap { origin in
            let screen = source ?? (origin == window.frame ? nil : displays.display(holding: origin, preferring: window.displayID)) ?? display(for: window)
            var history = held.history ?? screen.map { screen in WindowHistory(from: origin, in: screen.usableBounds, depth: policy.undoDepth) }
            history?.record(frame, after: origin)
            return history
        }
        return held.with { window in window.history = recorded ?? held.history }
    }

    private func positioning(_ window: WindowSnapshot, at frame: CGRect, on display: Display?, in space: Tagged<Space, UInt64>?, from origin: WindowSnapshot) -> WindowSnapshot {
        window.with { moved in
            moved.spaceID = space ?? display.flatMap { target in target.id == origin.displayID ? nil : activeSpaceByDisplay[target.uuid] } ?? origin.spaceID
            moved.displayID = display?.id ?? origin.displayID
            moved.frame = frame
        }
    }

    func written(_ requests: [FrameWriteRequest?]) -> [DesktopEffect] {
        let writes = requests.compactMap(\.self)
        return writes.isEmpty ? [] : [.writeFrames(writes)]
    }

    // --- [RESULTS]

    mutating func settle(
        _ request: FrameWriteRequest, with outcome: FrameWriteOutcome?, from previous: DesktopState, confirmingArrival arrival: Result<WindowRecord?, WindowServerError>? = nil,
        placing writes: [CGWindowID: WorkspacePlacementPlan.Write]? = nil
    ) -> WindowServerError? {
        let id = WindowSnapshot.ID(rawValue: request.windowID)
        let selected = (writes ?? previous.pendingWorkspacePlacement?.writes)?[request.windowID]
        let placement = selected.flatMap { write in write.request == request ? write : nil }
        let prior = placement?.window ?? previous.windows[id]
        let live = windows[id].flatMap { current in
            let owner = current.pid == request.pid && (request.expectedProcess == nil || request.expectedProcess == current.process)
            return owner && current.frame == request.targetFrame && prior.map(current.isSameOccupant(as:)) != false ? current : nil
        }
        switch live {
        case _ where pendingWorkspacePlacement?.writes[request.windowID] != placement: return .cancelled
        case nil:
            settleWorkspacePlacement(placement, accepted: false)
            return .cancelled
        case let current?:
            let landed = arrival?.success.flatMap(\.self).flatMap { record in current.matches(record) ? record.bounds : nil }
            let achieved = [landed, outcome?.observedFrame].compactMap(\.self).first(where: \.isFiniteNonEmpty)
            settleHistory(of: current, achieving: achieved == prior?.frame ? nil : achieved, from: previous)
            windows[id] = settledPosition(of: current, at: achieved, from: prior)
            settleDrag(of: prior ?? current, requesting: request.targetFrame, achieving: achieved, from: previous)
            let refusal = arrival.flatMap { arrival in confirmTransfer(of: current, observed: arrival) }
            let accepted = outcome?.applied != nil && refusal == nil
            settleWorkspacePlacement(placement, accepted: accepted && achieved != nil)
            settleManagement(of: current, accepted: accepted, from: previous)
            return refusal
        }
    }

    private mutating func settleHistory(of window: WindowSnapshot, achieving frame: CGRect?, from previous: DesktopState) {
        let settled = previous.managed[window.id]?.history
        let current = managed[window.id]?.history
        managed[window.id]?.history = current.flatMap { pending in
            let isSettling = pending != settled && pending.appliedFrame == window.frame
            var applied = pending
            applied.appliedFrame = frame ?? pending.appliedFrame
            return isSettling && frame == nil ? settled : isSettling ? applied : pending
        }
    }

    private func settledPosition(of window: WindowSnapshot, at frame: CGRect?, from prior: WindowSnapshot?) -> WindowSnapshot {
        switch (frame, prior) {
        case (window.frame?, _), (nil, nil): return window
        case (let frame?, _):
            let display = displays.display(holding: frame, preferring: window.displayID) ?? self.display(for: window)
            return positioning(window, at: frame, on: display, in: display?.id == window.displayID ? window.spaceID : nil, from: prior ?? window)
        case (nil, let source?): return positioning(window, at: source.frame, on: nil, in: nil, from: source)
        }
    }

    private mutating func settleDrag(of before: WindowSnapshot, requesting target: CGRect, achieving frame: CGRect?, from previous: DesktopState) {
        let id = before.id
        interactionMode =
            interactionMode[case: \.dragging].map { session in
                .dragging(session.observing(frame: frame, previous: before.frame, insteadOf: target, for: id, tolerance: policy.trackingFrameWrite.tolerance.size))
            } ?? interactionMode
        let released = interactionMode == .idle ? previous.interactionMode[case: \.dragging] : nil
        let unrecorded = released.flatMap { drag in drag.split == nil && managed[id]?.history == previous.managed[id]?.history ? drag : nil }
        saveFrameHistory(frame ?? before.frame, after: unrecorded?.departures[id], for: before, on: unrecorded?.sourceDisplay)
    }

    private mutating func settleManagement(of window: WindowSnapshot, accepted: Bool, from previous: DesktopState) {
        let id = window.id
        let zones = managed[id]?.pendingZones.take()
        let prior = previous.managed[id] ?? ManagedWindow()
        edgeHidden[id: id] = accepted ? edgeHidden[id: id] : previous.edgeHidden[id: id]
        cycles[id] = accepted ? cycles[id] : previous.cycles[id]
        managed[id] = accepted ? managed[id] : managed[id]?.with { next in (next.releaseFrame, next.pendingEdge, next.awaitsReveal) = (prior.releaseFrame, prior.pendingEdge, false) }
        join(window, in: zones.flatMap { selection in accepted && accepts(selection) && windows[id]?.displayID == selection.display.id ? selection : nil })
    }

    mutating func confirmTransfer(of target: WindowSnapshot, observed: Result<WindowRecord?, WindowServerError>) -> WindowServerError? {
        let id = target.id
        let record = observed.success.flatMap(\.self)
        let location = record.flatMap { record in
            display(for: record, preferring: target.displayID).flatMap { screen in space(of: record, on: screen, preferring: target.spaceID).map { space in (screen, space) } }
        }
        switch (record, location) {
        case _ where windows[id]?.isSameOccupant(as: target) != true: return .cancelled
        case (let record?, let (screen, space)?) where target.matches(record) && record.bounds.isFiniteNonEmpty && (target.isSticky || record.spaceIDs == [space]):
            let actual = positioning(target, at: record.bounds, on: screen, in: space, from: target).with { window in window.nativeMembershipConfirmed = true }
            let key = workspaceKey(for: actual) ?? workspaceKey(on: ZoneSurfaceKey(displayUUID: screen.uuid, spaceID: space))
            windows[id] = actual
            assign(id, to: key)
            seed([actual], in: key)
            let physical = displays.display(holding: record.bounds, preferring: target.displayID)
            return space == target.spaceID && screen.id == target.displayID && physical?.id == target.displayID ? nil : .readBack(.rect(record.bounds))
        case (let record?, _) where record.ownerPID != target.pid || record.ownerConnectionID != nil && !target.matches(record):
            windows[id]?.nativeMembershipConfirmed = false
            return .noSuchProcess
        case (_, _):
            windows[id]?.nativeMembershipConfirmed = false
            return observed.failure ?? .unansweredMayHaveRun
        }
    }

    // --- [FOCUS]

    mutating func hoverWindow(at cursor: CGPoint) -> [DesktopEffect] {
        let isSettled = policy.hoverFocus != nil && hover.spaces == activeSpaceByDisplay
        let target = isSettled ? resolveWindow(for: .underCursor(point: cursor))?.id : nil
        hover = HoveredWindow(window: target == focusedWindowID ? nil : target, spaces: activeSpaceByDisplay)
        return []
    }

    mutating func focusHovered(_ window: WindowSnapshot, isReachable: Bool) -> [DesktopEffect] {
        let isPending = hover.window == window.id
        let isDue = isPending && isReachable && interactionMode == .idle && focusFailure == nil && current(window) != nil && focusedWindow?.asksBeforeOthers != true
        hover.window = isPending ? nil : hover.window
        return (isDue ? policy.hoverFocus : nil).map { focus(window.id, pointerRaises: $0.raises) } ?? []
    }

    func handsOffFocus(to window: WindowSnapshot) -> Bool { focusedWindow?.pid == window.pid && focusedWindowID != window.id }

    mutating func focus(_ id: WindowSnapshot.ID?, pointerRaises: Bool? = nil, _ patch: (inout WindowSnapshot) -> Void = { _ in }) -> [DesktopEffect] {
        id.flatMap { id in windows[id] }.map { window -> [DesktopEffect] in
            let handoff = handsOffFocus(to: window)
            windows[window.id] = window.with(patch)
            promote(window.id)
            let warps = pointerRaises == nil && policy.cursorFollowFocus
            return [.focusWindow(window: window, sameAppHandoff: handoff, raises: pointerRaises ?? true)] + (warps ? [.warpCursor(CGPoint(x: window.frame.midX, y: window.frame.midY))] : [])
        } ?? []
    }

    mutating func acceptFocus(of window: WindowSnapshot, by application: RunningApplication?) {
        frontmost = application ?? frontmost
        focusFailure = nil
        promote(window.id)
    }

    mutating func promote(_ id: WindowSnapshot.ID?) {
        nextMRURank += id == nil || id == focusedWindowID ? 0 : 1
        focusedWindowID = id
        let ranked = focusedWindow.map { window in [window.id: window.with { window in window.mruRank = -nextMRURank }] }
        windows.merge(ranked ?? [:]) { _, latest in latest }
    }
}

extension [DesktopEffect] {
    fileprivate var joiningFrameWrites: Self {
        let writes = compactMap { effect in effect[case: \.writeFrames] }.flatMap(\.self)
        let first = firstIndex { effect in effect.is(\.writeFrames) }
        return indexed().compactMap { index, effect in index == first ? .writeFrames(writes) : effect.is(\.writeFrames) ? nil : effect }
    }
}
