internal import AccessibilityControl
internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [COMMANDS]

    mutating func execute(_ command: WindowCommand, on target: WindowTarget, shiftHeld: Bool = false, sequenceOrigin: UUID? = nil, cycling: CycleTransition = .advance) -> [DesktopEffect] {
        switch command {
        case .place(let placement): carryOut(placement, on: target)
        case .cycle(let id, let steps, let reverseOnShift):
            resolveWindow(for: target).map { (window: WindowSnapshot) -> [DesktopEffect] in
                let transition = cycling == .retainCurrent ? cycling : reverseOnShift && shiftHeld ? .reverse : cycling
                let stepped = managed[window.id, default: ManagedWindow()].cycle.stepping(id, through: steps, transition: transition, origin: sequenceOrigin)
                managed[window.id, default: ManagedWindow()].cycle = stepped.progress
                return stepped.step.map { step in execute(step, on: .window(id: window.id), shiftHeld: shiftHeld && !reverseOnShift, cycling: cycling == .retainCurrent ? cycling : .advance) } ?? []
            } ?? []
        case .tile(let command): tile(command, on: target)
        case .strip(let command): editStrip(command, on: target)
        case .arrange(.tile(let columns)): arrangeWindows(.tile(columns: columns), around: target)
        case .arrange(.cascade): arrangeWindows(.cascade(policy.cascade), around: target)
        case .arrange(.reverse): arrangeWindows(.reverse, around: target)
        case .switcher(.move(let direction)): stepSwitcher(direction)
        case .switcher(.perform(let command)): performSwitcherAction(command)
        case .switcher(.open(let slot)): openSwitcher(slot: slot)
        case .zones(.edit(let surface)): (surface ?? activeDisplay.map(surfaceKey(for:))).map { surface in beginZoneEditing(surface) } ?? []
        case .zones(.assign(let layout, let surface)): assignZoneLayout(layout, to: surface)
        case .zones(.quickSwitch(let hotkey, let displayID)): switchZoneLayout(hotkey: hotkey, on: displayID)
        case .zones(.cycleTab(let surface, let zoneIndex, let reverse)): cycleZoneTab(on: surface, zone: zoneIndex, order: reverse ? .reverse : .forward)
        case .workspace(.capture(let name, let id)): captureWorkspaceLayout(named: name, id: id)
        case .workspace(.editCapture(let name, let id)): beginWorkspaceCapture(named: name, id: id)
        case .workspace(.apply(let id)): workspaceLayouts[id].map { layout in applyWorkspaceLayout(layout) } ?? []
        case .workspace(.applyNamed(let name)): workspaceLayout(named: name).map { layout in applyWorkspaceLayout(layout) } ?? []
        case .workspace(.save(let layout)): saveWorkspaceLayout(layout)
        case .workspace(.delete(let id)): workspaceLayouts.removeValue(forKey: id).map { _ in [DesktopEffect.deleteWorkspaceLayout(id: id)] } ?? []
        case .workspace(.undoLayout): rewindWorkspaceLayout(.undo)
        case .workspace(.redoLayout): rewindWorkspaceLayout(.redo)
        case .workspace(.switchTo(let slot, let surface)):
            (surface ?? activeDisplay.map(surfaceKey(for:))).map { destination in activateWorkspace(LogicalWorkspaceKey(surface: destination, slot: slot)) } ?? []
        case .workspace(.toggleScratchpad(let name)): toggleScratchpad(named: name)
        case .workspace(.setLayoutMode(let target, let mode)): workspaceKey(for: target).map { key in cancelStripSwipe() + setLayoutMode(mode, for: key) } ?? []
        case .workspace(.moveWindow(let workspace)): cancelStripSwipe() + (resolveWindow(for: target).map { window in moveWorkspaceWindow(window, to: workspace) } ?? [])
        case .display(let selector):
            locate(target).flatMap { window, current in
                displays.display(selector, from: current.id, order: policy.displayOrder, wraps: policy.wrapDisplays).flatMap { display in
                    display.id == current.id
                        ? nil : placement(of: .proportional(from: current.paddedBounds(using: policy.padding)), for: window, on: display).map { moved in place(window.id, at: moved, on: display) }
                }
            } ?? []
        case .space(.next): switchNativeSpace(.next)
        case .space(.previous): switchNativeSpace(.previous)
        case .space(.index(let slot)): switchNativeSpace(.space(slot))
        case .system(.minimizeOthers):
            resolveWindow(for: target).map { window in
                projectedWindows { other in other.id != window.id && other.spaceID == window.spaceID && stash[id: other.id] == nil && !other.isFullscreen }.map { other in
                    DesktopEffect.performSystemCommand(windowID: other.id, pid: other.pid, command: .minimize)
                }
            } ?? []
        case .system(let system): resolveWindow(for: target).map { window in [.performSystemCommand(windowID: window.id, pid: window.pid, command: system)] } ?? []
        case .stash(let edge): stashWindow(target, at: edge)
        case .unstash(let edge): unstashWindows(at: edge)
        case .paired(let primary, let opposite): execute(shiftHeld ? opposite : primary, on: target, sequenceOrigin: sequenceOrigin, cycling: cycling)
        }
    }

    private mutating func carryOut(_ placement: WindowCommand.Placement, on target: WindowTarget) -> [DesktopEffect] {
        switch placement {
        case .frame, .grid, .initial:
            locate(target).flatMap { window, display in self.placement(of: placement, for: window, on: display).map { placed in place(window.id, at: placed, on: display) } } ?? []
        case .zone, .zoneSpan: locate(target).flatMap { window, display in zoneSelection(placement, on: display).map { zoned in snap(window, into: zoned, on: display) } } ?? []
        case .undo:
            resolveWindow(for: target).map { (window: WindowSnapshot) -> [DesktopEffect] in
                let frame = managed[window.id]?.history?.undo()
                return commitFrames(frame.map { frame in [window.id: frame] } ?? [:], history: .skip)
            } ?? []
        }
    }

    private mutating func switchNativeSpace(_ target: NativeSpaceTarget) -> [DesktopEffect] {
        pendingActivation = nil
        return [.switchNativeSpace(target)]
    }

    private mutating func arrangeWindows(_ arrangement: WindowArrangement, around target: WindowTarget) -> [DesktopEffect] {
        let anchor = resolveWindow(for: target)
        return switch (anchor.flatMap { window in display(for: window) } ?? activeDisplay, anchor?.spaceID ?? activeSpaceID) {
        case (let display?, let space?):
            commitFrames(
                arrangement.frames(
                    of: neighbors(on: display, in: space).map { window in (id: window.id, frame: window.frame) }, in: display.paddedBounds(using: policy.padding), gap: policy.padding.windowGap,
                    minimumSize: { _ in policy.minimumWindowSize }), on: display)
        case (nil, _), (_, nil): []
        }
    }

    // --- [FRAMES]

    func frame(of command: WindowCommand, for window: WindowSnapshot, on display: Display) -> CGRect? {
        switch command {
        case .place(let placement): frame(of: placement, for: window, on: display)
        case .cycle(let id, let steps, _):
            managed[window.id, default: ManagedWindow()].cycle.stepping(id, through: steps, transition: .retainCurrent).step.flatMap { step in frame(of: step, for: window, on: display) }
        case .paired(let primary, _): frame(of: primary, for: window, on: display)
        default: nil
        }
    }

    private func frame(of placement: WindowCommand.Placement, for window: WindowSnapshot, on display: Display) -> CGRect? {
        switch placement {
        case .frame, .grid, .initial: self.placement(of: placement, for: window, on: display)?.frame
        case .zone, .zoneSpan: zoneSelection(placement, on: display)?.frame
        case .undo: managed[window.id]?.history?.undoStack.last
        }
    }

    private func placement(of placement: WindowCommand.Placement, for window: WindowSnapshot, on display: Display) -> WindowPlacement? {
        switch placement {
        case .frame(let action, _): self.placement(of: action, for: window, on: display)
        case .grid(let cell): self.placement(of: .region(rect: cell.region), for: window, on: display)
        case .initial: managed[window.id]?.history?.initialFrame(in: display.usableBounds).map { frame in WindowPlacement(frame: frame, bounds: display.usableBounds) }
        case .zone, .zoneSpan, .undo: nil
        }
    }

    func placement(of action: WindowAction, for window: WindowSnapshot, on display: Display) -> WindowPlacement? {
        let placed: WindowAction = action == .fill(avoiding: []) ? .fill(avoiding: neighbors(on: display, in: window.spaceID).filter { other in other.id != window.id }.map(\.frame)) : action
        return WindowPlacement(
            placed, on: display, current: window.frame, initial: managed[window.id]?.history?.initialFrame(in: display.usableBounds), padding: policy.padding, minimumSize: policy.minimumWindowSize)
    }

    mutating func place(_ id: WindowSnapshot.ID, at placement: WindowPlacement, on display: Display, history: FrameHistoryPolicy = .record) -> [DesktopEffect] {
        written([move(id, to: placement.frame, on: display, history: history, placement: placement)])
    }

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
        (frame.isFiniteNonEmpty ? windows[id] : nil).flatMap { (window: WindowSnapshot) -> FrameWriteRequest? in
            let target = display ?? (frame == window.frame ? nil : displays.display(holding: frame, preferring: window.displayID))
            switch history.origin(of: window) {
            case let origin?: saveFrameHistory(frame, after: origin.frame, for: window, on: origin.display)
            case nil: ()
            }
            windows[id] = positioning(window, at: frame, on: target, in: space, from: window)
            return switch (reasserting, frame) {
            case (false, window.frame): nil
            default: FrameWriteRequest(windowID: id.rawValue, pid: window.pid, targetFrame: frame, ownerConnection: window.ownerConnection ?? 0, animates: animates, placement: placement)
            }
        }
    }

    mutating func saveFrameHistory(_ frame: CGRect, after origin: CGRect?, for window: WindowSnapshot, on source: Display? = nil) {
        switch origin {
        case let origin? where origin != frame:
            let overlapped = origin == window.frame ? nil : displays.display(holding: origin, preferring: window.displayID)
            let history =
                managed[window.id]?.history ?? (source ?? overlapped ?? display(for: window)).map { display in WindowHistory(from: origin, in: display.usableBounds, depth: policy.undoDepth) }
            managed[window.id, default: ManagedWindow()].history = history
            managed[window.id]?.history?.record(frame, after: origin)
        case .some, nil: ()
        }
    }

    mutating func settle(_ request: FrameWriteRequest, with outcome: FrameWriteOutcome?, from previous: DesktopState, confirmingArrival arrival: WindowRecord?? = nil) -> WindowServerError? {
        let id = WindowSnapshot.ID(rawValue: request.windowID)
        let placement = pendingWorkspacePlacement?.write(matching: request)
        let preceding = previous.windows[id]
        let prior = placement?.source ?? preceding
        switch windows[id] {
        case let current? where current.pid == request.pid && current.frame == request.targetFrame && prior.map({ $0.creationRank == current.creationRank && current.matches($0) }) != false:
            let landed = arrival.flatMap { $0 }.flatMap { current.matches($0) ? $0.bounds : nil }
            let achieved = [landed, outcome?.observedFrame].compactMap(\.self).first(where: \.isFiniteNonEmpty)
            let settledHistory = preceding.flatMap { window in previous.managed[window.id]?.history }
            switch (managed[id]?.history, achieved) {
            case (var pending?, let frame?) where pending != settledHistory && pending.appliedFrame == request.targetFrame && frame != prior?.frame:
                pending.appliedFrame = frame
                managed[id, default: ManagedWindow()].history = pending
            case (let pending?, _) where pending != settledHistory && pending.appliedFrame == request.targetFrame: managed[id, default: ManagedWindow()].history = settledHistory
            default: ()
            }
            switch (achieved, prior) {
            case (let frame?, _) where frame != current.frame:
                let display = displays.display(holding: frame, preferring: current.displayID) ?? self.display(for: current)
                let space = display?.id == current.displayID ? current.spaceID : nil
                windows[id] = positioning(current, at: frame, on: display, in: space, from: prior ?? current)
            case (nil, let source?): windows[id] = positioning(current, at: source.frame, on: nil, in: nil, from: source)
            default: ()
            }
            switch (interactionMode, prior, previous.interactionMode[case: \.dragging]) {
            case (.dragging(let session), _, _): interactionMode = .dragging(session.observing(frame: achieved, previous: prior?.frame, insteadOf: request.targetFrame, for: id))
            case (.idle, let before?, let drag?) where drag.split == nil && managed[id]?.history == previous.managed[id]?.history:
                saveFrameHistory(achieved ?? before.frame, after: drag.origins[id], for: before, on: drag.sourceDisplay)
            default: ()
            }
            let refusal = arrival.flatMap { record in confirmTransfer(of: current, observed: record) }
            let accepted = outcome?.applied != nil && refusal == nil
            settleWorkspacePlacement(placement, accepted: accepted && achieved != nil)
            switch preceding {
            case .some where !accepted:
                stash[id: id] = previous.stash[id: id]
                managed[id, default: ManagedWindow()].releaseFrame = previous.managed[id]?.releaseFrame
                managed[id, default: ManagedWindow()].pendingEdge = previous.managed[id]?.pendingEdge
                managed[id]?.awaitsReveal = false
            default: ()
            }
            return refusal
        default:
            settleWorkspacePlacement(placement, accepted: false)
            return WindowServerError.cancelled
        }
    }

    mutating func confirmTransfer(of target: WindowSnapshot, observed: WindowRecord?) -> WindowServerError? {
        let id = target.id
        switch windows[id] {
        case let current? where current.creationRank == target.creationRank && current.matches(target):
            let location = observed.flatMap { record in
                display(for: record, preferring: target.displayID).flatMap { screen in space(of: record, on: screen, preferring: target.spaceID).map { space in (screen, space) } }
            }
            switch (observed, location) {
            case (let record?, let (screen, space)?) where target.matches(record) && record.bounds.isFiniteNonEmpty && (target.isSticky || record.spaceIDs == [space]):
                let reached = space == target.spaceID && screen.id == target.displayID
                let physical = displays.display(holding: record.bounds, preferring: target.displayID)
                let actual = positioning(target, at: record.bounds, on: screen, in: space, from: target).with { window in window.nativeMembershipConfirmed = true }
                windows[id] = actual
                switch workspaceKey(for: actual) {
                case let key?:
                    rehome(id, to: key)
                    seed([actual], in: key)
                case nil: ()
                }
                return reached && physical?.id == target.displayID ? nil : .readBack(.rect(record.bounds))
            case (let record?, _) where record.ownerPID != target.pid || record.ownerConnectionID != nil && !target.matches(record):
                windows[id]?.nativeMembershipConfirmed = false
                return .noSuchProcess
            default:
                windows[id]?.nativeMembershipConfirmed = false
                return .unansweredMayHaveRun
            }
        default: return .cancelled
        }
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

    // --- [INTERACTION]

    mutating func hoverWindow(at cursor: CGPoint) -> [DesktopEffect] {
        let isSettled = policy.hoverFocus != nil && hover.spaces == activeSpaceByDisplay
        let target = isSettled ? resolveWindow(for: .underCursor(point: cursor))?.id : nil
        hover = HoveredWindow(window: target == focusedWindowID ? nil : target, spaces: activeSpaceByDisplay)
        return []
    }

    mutating func focusHovered(_ id: WindowSnapshot.ID, isReachable: Bool) -> [DesktopEffect] {
        let isPending = hover.window == id
        let isDue = isPending && isReachable && interactionMode == .idle && focusedWindowID.flatMap { windows[$0] }?.asksBeforeOthers != true
        hover.window = isPending ? nil : hover.window
        return (isDue ? policy.hoverFocus : nil).map { policy in focus(id, by: .pointer(raises: policy.raises)) } ?? []
    }

    mutating func focus(_ id: WindowSnapshot.ID?, by cause: FocusCause = .command, _ patch: (inout WindowSnapshot) -> Void = { _ in }) -> [DesktopEffect] {
        id.flatMap { id in windows[id] }.map { (window: WindowSnapshot) -> [DesktopEffect] in
            let handoff = focusedWindowID.flatMap { id in windows[id]?.pid } == window.pid && focusedWindowID != window.id
            nextMRURank += 1
            focusedWindowID = window.id
            windows[window.id] = window.with { focused in
                patch(&focused)
                focused.mruRank = -nextMRURank
            }
            let (raises, warps) =
                switch cause {
                case .command: (true, policy.cursorFollowFocus)
                case .pointer(let raises): (raises, false)
                }
            return [.focusWindow(windowID: window.id, pid: window.pid, sameAppHandoff: handoff, raises: raises)] + (warps ? [.warpCursor(CGPoint(x: window.frame.midX, y: window.frame.midY))] : [])
        } ?? []
    }

    mutating func exitInteractionMode() -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session): return cancelDrag(session)
        case .swiping: return cancelStripSwipe()
        case .idle, .radial, .switcher, .zoneEditing, .capturingWorkspace:
            interactionMode = .idle
            return []
        }
    }

    // --- [WINDOWS]

    func locate(_ target: WindowTarget) -> (window: WindowSnapshot, display: Display)? { resolveWindow(for: target).flatMap { window in display(for: window).map { display in (window, display) } } }

    private func neighbors(on display: Display, in space: Tagged<Space, UInt64>) -> [WindowSnapshot] {
        projectedWindows { window in window.displayID == display.id && window.spaceID == space && !window.isFullscreen && stash[id: window.id] == nil }
    }
}
