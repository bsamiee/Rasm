internal import CasePathsCore
internal import CoreGraphics
internal import Foundation
internal import Tagged
internal import Desktop
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum FrameHistoryPolicy: Sendable {
    case record
    case recordFrom([WindowSnapshot.ID: CGRect], on: DisplayFrame?)
    case skip

    fileprivate func origin(of window: WindowSnapshot) -> (frame: CGRect, display: DisplayFrame?)? {
        switch self {
        case .record: (window.frame, nil)
        case .recordFrom(let origins, let display): origins[window.id].map { ($0, display) }
        case .skip: nil
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

extension DesktopState {
    // --- [COMMANDS]

    mutating func execute(_ command: WindowCommand, on target: WindowTarget, shiftHeld: Bool = false, sequenceOrigin: UUID? = nil, cycling: CycleTransition = .advance) -> [DesktopEffect] {
        switch command {
        case .place, .custom, .snapEdge, .initial:
            locate(target).flatMap { window, display in placement(of: command, for: window, on: display).map { placed in place(window.id, at: placed, on: display) } } ?? []
        case .zone, .zoneSpan: locate(target).flatMap { window, display in zoneSelection(command, on: display).map { zoned in snap(window, into: zoned, on: display) } } ?? []
        case .cycle(let id, let steps, let reverseOnShift):
            resolveWindow(for: target).map { (window: WindowSnapshot) -> [DesktopEffect] in
                let transition = cycling == .retainCurrent ? cycling : reverseOnShift && shiftHeld ? .reverse : cycling
                let stepped = cycles.stepping(CycleKey(windowID: window.id, cycleID: id), through: steps, transition: transition, origin: sequenceOrigin)
                cycles = stepped.store
                return stepped.step.map { step in execute(step, on: .window(id: window.id), shiftHeld: shiftHeld && !reverseOnShift, cycling: cycling == .retainCurrent ? cycling : .advance) } ?? []
            } ?? []
        case .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout, .stripMove, .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume,
            .stripExpel:
            tile(command, on: target)
        case .tileAll(let columns): arrangeWindows(.tile(columns: columns), around: target)
        case .cascadeAll: arrangeWindows(.cascade(), around: target)
        case .switcherMove(let direction): stepSwitcher(direction)
        case .switcherAction(let action): performSwitcherAction(action)
        case .switcherOpen(let slot): openSwitcher(slot: slot)
        case .editZones: activeDisplay.map { display in beginZoneEditing(surfaceKey(for: display)) } ?? []
        case .zones(.edit(let surface)): beginZoneEditing(surface)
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
                destination(of: selector, from: current).flatMap { display in
                    placement(of: .proportional(from: current.paddedBounds(using: policy.padding), to: display.paddedBounds(using: policy.padding)), for: window, on: display).map { moved in
                        place(window.id, at: moved, on: display)
                    }
                }
            } ?? []
        case .space(.next): switchNativeSpace(.next)
        case .space(.previous): switchNativeSpace(.previous)
        case .space(.index(let slot)): switchNativeSpace(.space(slot))
        case .system(.minimizeOthers):
            resolveWindow(for: target).map { window in
                orderedWindows.filter { other in other.id != window.id && other.spaceID == window.spaceID && other.isVisible }.map { other in
                    DesktopEffect.performSystemCommand(windowID: other.id, pid: other.pid, command: .minimize)
                }
            } ?? []
        case .system(let system): resolveWindow(for: target).map { window in [.performSystemCommand(windowID: window.id, pid: window.pid, command: system)] } ?? []
        case .stash(let edge): stashWindow(target, at: edge)
        case .unstash(let edge): unstashWindows(at: edge)
        case .undo:
            resolveWindow(for: target).map { (window: WindowSnapshot) -> [DesktopEffect] in
                let (rewound, frame) = ledger.undo(for: window.id)
                ledger = rewound
                return commitFrames(frame.map { frame in [window.id: frame] } ?? [:], history: .skip)
            } ?? []
        case .paired(let primary, let opposite): execute(shiftHeld ? opposite : primary, on: target, sequenceOrigin: sequenceOrigin, cycling: cycling)
        }
    }

    private func destination(of selector: DisplaySelector, from current: DisplayFrame) -> DisplayFrame? {
        let usable = DisplayFrame.zOrdered(displays.filter(\.isUsable), bounds: \.bounds)
        let clockwise = DisplayFrame.clockwise(usable, bounds: \.bounds)
        let position = clockwise.firstIndex { display in display.id == current.id }
        let chosen: DisplayFrame? =
            switch selector {
            case .next: position.map { index in clockwise[(index + 1) % clockwise.count] }
            case .previous: position.map { index in clockwise[(index + clockwise.count - 1) % clockwise.count] }
            case .direction(let direction): DisplayFrame.directionalTarget(from: current.id, direction: direction, in: usable)
            case .index(let slot): slot > 0 && slot <= usable.count ? usable[slot - 1] : nil
            }
        return chosen.flatMap { display in display.id == current.id ? nil : display }
    }

    private mutating func switchNativeSpace(_ target: NativeSpaceTarget) -> [DesktopEffect] {
        pendingActivation = nil
        return [.switchNativeSpace(target)]
    }

    private mutating func arrangeWindows(_ arrangement: WindowArrangement, around target: WindowTarget) -> [DesktopEffect] {
        let anchor = resolveWindow(for: target)
        return switch (anchor.flatMap { window in display(for: window) } ?? activeDisplay, anchor?.spaceID ?? activeSpaceID) {
        case let (display?, space?):
            commitFrames(
                arrangement.frames(
                    of: neighbors(on: display, in: space).map { window in (id: window.id, frame: window.frame, minSize: policy.minimumWindowSize, maxSize: nil) },
                    in: display.paddedBounds(using: policy.padding), gap: policy.padding.windowGap), on: display)
        case (nil, _), (_, nil): []
        }
    }

    // --- [FRAMES]

    func frame(of command: WindowCommand, for window: WindowSnapshot, on display: DisplayFrame) -> CGRect? {
        switch command {
        case .place, .custom, .snapEdge, .initial: placement(of: command, for: window, on: display)?.frame
        case .zone, .zoneSpan: zoneSelection(command, on: display)?.frame
        case .cycle(let id, let steps, _):
            cycles.stepping(CycleKey(windowID: window.id, cycleID: id), through: steps, transition: .retainCurrent).step.flatMap { step in frame(of: step, for: window, on: display) }
        case .undo: ledger.entries[window.id]?.undoStack.last
        case .paired(let primary, _): frame(of: primary, for: window, on: display)
        case .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout, .tileAll, .cascadeAll, .stripMove, .stripResize, .stripCenter,
            .stripToggleTabbed, .stripConsume, .stripExpel, .switcherMove, .switcherAction, .switcherOpen, .editZones, .zones, .workspace, .display, .space, .system, .stash, .unstash:
            nil
        }
    }

    private func placement(of command: WindowCommand, for window: WindowSnapshot, on display: DisplayFrame) -> WindowPlacement? {
        switch command {
        case .place(let action): placement(of: action, for: window, on: display)
        case .custom(_, let custom): placement(of: .custom(placement: custom), for: window, on: display)
        case .snapEdge(let edge): placement(of: .region(rect: WindowPlacement.maximize.divided(atDistance: 0.5, from: edge.rectEdge).slice), for: window, on: display)
        case .initial: ledger.initialFrame(for: window.id, mappedTo: display).map { frame in WindowPlacement(frame: frame, bounds: display.usableBounds) }
        default: nil
        }
    }

    func placement(of action: WindowAction, for window: WindowSnapshot, on display: DisplayFrame) -> WindowPlacement? {
        let placed: WindowAction = action == .fill(avoiding: []) ? .fill(avoiding: neighbors(on: display, in: window.spaceID).filter { other in other.id != window.id }.map(\.frame)) : action
        return WindowPlacement.resolve(
            placed, inWorkArea: display.paddedBounds(using: policy.padding), currentFrame: window.frame, initialFrame: ledger.initialFrame(for: window.id, mappedTo: display), padding: policy.padding,
            minimumSize: policy.minimumWindowSize)
    }

    mutating func place(_ id: WindowSnapshot.ID, at placement: WindowPlacement, on display: DisplayFrame, history: FrameHistoryPolicy = .record) -> [DesktopEffect] {
        let before = windows[id]
        let moved = move(id, to: placement.frame, on: display, history: history, placement: placement)
        return written([moved], affecting: before == windows[id] ? [] : [id])
    }

    mutating func commitFrames(
        _ frames: [WindowSnapshot.ID: CGRect], on display: DisplayFrame? = nil, history: FrameHistoryPolicy = .record, reasserting forced: Set<WindowSnapshot.ID> = [],
        accepting fit: (WindowSnapshot.ID, CGRect) -> WindowPlacement? = { _, _ in nil }
    ) -> [DesktopEffect] {
        let moved = frames.sorted { lhs, rhs in lhs.key < rhs.key }.map { id, frame in
            let before = windows[id]
            let write = move(id, to: frame, on: display, history: history, placement: fit(id, frame), reasserting: forced.contains(id))
            return (write: write, change: before == windows[id] ? nil : id)
        }
        return written(moved.map(\.write), affecting: Set(moved.compactMap(\.change)))
    }

    mutating func move(
        _ id: WindowSnapshot.ID, to frame: CGRect, on display: DisplayFrame? = nil, space: Tagged<Space, UInt64>? = nil, lane: WriteLane = .ordinary, history: FrameHistoryPolicy = .skip,
        placement: WindowPlacement? = nil, reasserting: Bool = false
    ) -> FrameWriteRequest? {
        (frame.isFiniteNonEmpty ? windows[id] : nil).flatMap { (window: WindowSnapshot) -> FrameWriteRequest? in
            let target = display ?? (frame == window.frame ? nil : DisplayFrame.greatestOverlap(for: frame, in: displays, preferring: window.displayID))
            _ = history.origin(of: window).map { origin in saveFrameHistory(frame, after: origin.frame, for: window, on: origin.display) }
            windows[id] = positioning(window, at: frame, on: target, in: space, from: window)
            return frame != window.frame || reasserting ? FrameWriteRequest(windowID: id.rawValue, pid: window.pid, targetFrame: frame, lane: lane, placement: placement) : nil
        }
    }

    mutating func saveFrameHistory(_ frame: CGRect, after origin: CGRect?, for window: WindowSnapshot, on source: DisplayFrame? = nil) {
        let display =
            source
            ?? origin.flatMap { origin in
                origin == window.frame ? self.display(for: window) : DisplayFrame.greatestOverlap(for: origin, in: displays, preferring: window.displayID) ?? self.display(for: window)
            }
        ledger = display.flatMap { source in origin.map { ledger.recording(frame, previousFrame: $0, for: window.id, in: source) } } ?? ledger
    }

    mutating func settle(_ request: FrameWriteRequest, with outcome: FrameWriteOutcome?, from previous: DesktopState, confirmingWith arrivals: [CGWindowID: WindowRecord]? = nil) -> WindowServerError?
    {
        let id = WindowSnapshot.ID(rawValue: request.windowID)
        let placementSource = pendingWorkspacePlacement?.write(matching: request)?.source
        switch windows[id] {
        case let current? where current.pid == request.pid && current.frame == request.targetFrame && (placementSource?.creationRank ?? current.creationRank) == current.creationRank:
            let preceding = previous.windows[id].flatMap { $0.pid == current.pid && $0.creationRank == current.creationRank ? $0 : nil }
            let prior = placementSource ?? preceding
            let readBack: CGRect? =
                switch outcome {
                case .failure(let error):
                    switch error.reason {
                    case .readBack(.rect(let frame)): frame
                    default: nil
                    }
                default: outcome?.applied
                }
            let achieved = readBack.flatMap { $0.isFiniteNonEmpty ? $0 : nil }
            ledger.settle(request.targetFrame, for: id, applied: achieved, previousFrame: prior?.frame, restoring: preceding.flatMap { previous.ledger.entries[$0.id] })
            switch (achieved, prior) {
            case let (frame?, _) where frame != current.frame:
                let display = DisplayFrame.greatestOverlap(for: frame, in: displays, preferring: current.displayID) ?? self.display(for: current)
                let space = display?.id == current.displayID ? current.spaceID : nil
                windows[id] = positioning(current, at: frame, on: display, in: space, from: prior ?? current)
            case let (nil, source?): windows[id] = positioning(current, at: source.frame, on: nil, in: nil, from: source)
            default: break
            }
            switch (interactionMode, achieved) {
            case (.dragging(let session), _): interactionMode = .dragging(session.observing(frame: achieved, previous: prior?.frame, insteadOf: request.targetFrame, for: id))
            case (.idle, _):
                _ = prior.flatMap { before in
                    previous.interactionMode[case: \.dragging].flatMap { drag in
                        drag.split == nil && ledger.entries[id] == previous.ledger.entries[id]
                            ? saveFrameHistory(achieved ?? before.frame, after: drag.origins[id], for: before, on: drag.sourceDisplay) : nil
                    }
                }
            default: break
            }
            let refusal = arrivals.flatMap { records in confirmTransfer(of: current, observed: records[request.windowID]) }
            let accepted = outcome?.applied != nil && refusal == nil
            settleWorkspacePlacement(request, accepted: accepted && achieved != nil)
            switch preceding {
            case .some where !accepted:
                stash.entries[id] = previous.stash.entries[id]
                deferredUnstashFrames[id] = previous.deferredUnstashFrames[id]
                deferredStashEdges[id] = previous.deferredStashEdges[id]
                pendingStashReveals.remove(id)
            default: break
            }
            return refusal
        default:
            settleWorkspacePlacement(request, accepted: false)
            return WindowServerError(subject: "window \(request.windowID) frame", reason: .cancelled)
        }
    }

    private mutating func confirmTransfer(of target: WindowSnapshot, observed: WindowRecord?) -> WindowServerError? {
        let id = target.id
        let match = observed.flatMap { record in DisplayFrame.greatestOverlap(for: record.bounds, in: displays, preferring: windows[id]?.displayID) }
        switch (observed, match, observed?.spaceIDs.first) {
        case let (record?, screen?, first?) where record.ownerPID == target.pid && record.bounds.isFiniteNonEmpty:
            let reached = record.spaceIDs.contains(target.spaceID.rawValue)
            let space = reached ? target.spaceID : .init(rawValue: first)
            let actual = positioning(target, at: record.bounds, on: screen, in: space, from: target).with { window in window.nativeMembershipConfirmed = true }
            windows[id] = actual
            _ = workspaceKey(for: actual).map { key in
                rehome(id, to: key)
                seed([actual], in: key)
            }
            return reached && screen.id == target.displayID ? nil : .init(subject: "transfer window \(id.rawValue)", reason: .readBack(.rect(record.bounds)))
        default:
            windows[id]?.nativeMembershipConfirmed = false
            return .init(subject: "transfer window \(id.rawValue)", reason: .unansweredMayHaveRun)
        }
    }

    private func positioning(_ window: WindowSnapshot, at frame: CGRect, on display: DisplayFrame?, in space: Tagged<Space, UInt64>?, from origin: WindowSnapshot) -> WindowSnapshot {
        window.with { moved in
            moved.spaceID = space ?? display.flatMap { target in target.id == origin.displayID ? nil : activeSpaceByDisplay[target.uuid] } ?? origin.spaceID
            moved.displayID = display?.id ?? origin.displayID
            moved.frame = frame
        }
    }

    func written(_ requests: [FrameWriteRequest?], affecting changed: Set<WindowSnapshot.ID> = []) -> [DesktopEffect] {
        let writes = requests.compactMap(\.self)
        return (writes.isEmpty ? [] : [.writeFrames(writes)]) + focusBorder(affecting: changed.union(writes.map { write in WindowSnapshot.ID(rawValue: write.windowID) }))
    }

    // --- [FOCUS_AND_MODES]

    mutating func focus(_ id: WindowSnapshot.ID?, _ patch: (inout WindowSnapshot) -> Void = { _ in }) -> [DesktopEffect] {
        id.flatMap { id in windows[id] }.map { (window: WindowSnapshot) -> [DesktopEffect] in
            let handoff = focusedWindowID.flatMap { id in windows[id]?.pid } == window.pid && focusedWindowID != window.id
            nextMRURank += 1
            focusedWindowID = window.id
            windows[window.id] = window.with { focused in
                patch(&focused)
                focused.mruRank = -nextMRURank
            }
            return [.focusWindow(windowID: window.id, pid: window.pid, sameAppHandoff: handoff), focusBorder]
                + (policy.cursorFollowFocus ? [.warpCursor(CGPoint(x: window.frame.midX, y: window.frame.midY))] : [])
        } ?? []
    }

    mutating func exitInteractionMode() -> [DesktopEffect] {
        switch interactionMode {
        case .idle: []
        case .radial: cancelRadial()
        case .dragging(let session): cancelDrag(session)
        case .switcher: cancelSwitcher()
        case .zoneEditing: cancelZoneEditing()
        case .capturingWorkspace: cancelWorkspaceCapture()
        case .swiping: cancelStripSwipe()
        }
    }

    // --- [WINDOWS]

    func locate(_ target: WindowTarget) -> (window: WindowSnapshot, display: DisplayFrame)? {
        resolveWindow(for: target).flatMap { window in display(for: window).map { display in (window, display) } }
    }

    private func neighbors(on display: DisplayFrame, in space: Tagged<Space, UInt64>) -> [WindowSnapshot] {
        orderedWindows.filter { window in window.displayID == display.id && window.spaceID == space && window.isVisible && stash.entries[window.id] == nil }
    }
}
