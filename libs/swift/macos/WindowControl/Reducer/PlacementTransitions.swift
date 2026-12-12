internal import CoreGraphics
internal import Foundation
internal import Tagged
internal import Desktop
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum FrameHistoryPolicy: Sendable {
    case record
    case recordFrom([WindowSnapshot.ID: CGRect])
    case skip

    fileprivate func origin(of window: WindowSnapshot) -> CGRect? {
        switch self {
        case .record: window.frame
        case .recordFrom(let origins): origins[window.id]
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
            locate(target).flatMap { window, display in frame(of: command, for: window, on: display).map { placed in commitFrames([window.id: placed], on: display) } } ?? []
        case .zone, .zoneSpan: locate(target).flatMap { window, display in zoneSelection(command, on: display).map { zoned in snap(window, into: zoned, on: display) } } ?? []
        case .cycle(let id, let steps, let reverseOnShift):
            resolveWindow(for: target).map { (window: WindowSnapshot) -> [DesktopEffect] in
                let stepped = cycles.stepping(CycleKey(windowID: window.id, cycleID: id), through: steps, transition: reverseOnShift && shiftHeld ? .reverse : cycling, origin: sequenceOrigin)
                cycles = stepped.store
                return stepped.step.map { step in execute(step, on: .window(id: window.id), shiftHeld: shiftHeld && !reverseOnShift) } ?? []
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
        case .workspace(.switchTo(let slot)): switchVirtualWorkspace(to: slot)
        case .workspace(.toggleScratchpad(let name)): toggleScratchpad(named: name)
        case .workspace(.setLayoutMode(let spaceID, let mode)): (spaceID ?? activeSpaceID).map { id in cancelStripSwipe() + setLayoutMode(mode, for: id) } ?? []
        case .display(let selector):
            locate(target).flatMap { window, current in
                destination(of: selector, from: current).flatMap { display in
                    frame(of: .proportional(from: current.paddedBounds(using: policy.padding), to: display.paddedBounds(using: policy.padding)), for: window, on: current).map { moved in
                        commitFrames([window.id: moved], on: display)
                    }
                }
            } ?? []
        case .space(.next): [.switchNativeSpace(.next)]
        case .space(.previous): [.switchNativeSpace(.previous)]
        case .space(.index(let slot)): [.switchNativeSpace(.space(slot))]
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
            case .index(let slot): usable.indices.contains(slot - 1) ? usable[slot - 1] : nil
            }
        return chosen.flatMap { display in display.id == current.id ? nil : display }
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
        case .place(let action): frame(of: action, for: window, on: display)
        case .custom(_, let placement): frame(of: .custom(placement: placement), for: window, on: display)
        case .snapEdge(let edge): frame(of: .region(rect: WindowPlacement.maximize.divided(atDistance: 0.5, from: edge.rectEdge).slice), for: window, on: display)
        case .zone, .zoneSpan: zoneSelection(command, on: display)?.frame
        case .cycle(let id, let steps, _):
            cycles.stepping(CycleKey(windowID: window.id, cycleID: id), through: steps, transition: .resumeCurrent).step.flatMap { step in frame(of: step, for: window, on: display) }
        case .undo: ledger.entries[window.id]?.undoStack.last
        case .initial: ledger.initialFrame(for: window.id, mappedTo: display)
        case .paired(let primary, _): frame(of: primary, for: window, on: display)
        case .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout, .tileAll, .cascadeAll, .stripMove, .stripResize, .stripCenter,
            .stripToggleTabbed, .stripConsume, .stripExpel, .switcherMove, .switcherAction, .switcherOpen, .editZones, .zones, .workspace, .display, .space, .system, .stash, .unstash:
            nil
        }
    }

    func frame(of action: WindowAction, for window: WindowSnapshot, on display: DisplayFrame) -> CGRect? {
        let history = ledger.entries[window.id]
        let placed: WindowAction = action == .fill(avoiding: []) ? .fill(avoiding: neighbors(on: display, in: window.spaceID).filter { other in other.id != window.id }.map(\.frame)) : action
        return WindowPlacement.resolve(
            placed, in: display.paddedBounds(using: policy.padding), currentFrame: window.frame, initialFrame: history?.initialFrame, lastAppliedFrame: history?.lastAppliedFrame,
            padding: policy.padding, minimumSize: policy.minimumWindowSize)?.frame
    }

    mutating func commitFrames(_ frames: [WindowSnapshot.ID: CGRect], on display: DisplayFrame? = nil, history: FrameHistoryPolicy = .record) -> [DesktopEffect] {
        let moved = frames.sorted { lhs, rhs in lhs.key < rhs.key }.map { id, frame in move(id, to: frame, on: display, history: history) }
        return written(moved)
    }

    mutating func move(_ id: WindowSnapshot.ID, to frame: CGRect, on display: DisplayFrame? = nil, lane: WriteLane = .ordinary, history: FrameHistoryPolicy = .skip) -> FrameWriteRequest? {
        windows[id].flatMap { (window: WindowSnapshot) -> FrameWriteRequest? in
            let target = display ?? DisplayFrame.greatestOverlap(for: frame, in: displays) ?? self.display(for: window)
            ledger =
                switch (history.origin(of: window), target) {
                case let (origin?, target?) where origin != frame: ledger.recording(frame, previousFrame: origin, for: id, in: target)
                case (.some, _), (nil, _): ledger
                }
            windows[id] = window.with { moved in
                moved.spaceID = target.flatMap { target in target.id == moved.displayID ? nil : activeSpaceByDisplay[target.uuid] } ?? moved.spaceID
                moved.displayID = target?.id ?? moved.displayID
                moved.frame = frame
            }
            return frame == window.frame ? nil : FrameWriteRequest(windowID: id.rawValue, pid: window.pid, targetFrame: frame, lane: lane)
        }
    }

    mutating func settle(_ request: FrameWriteRequest, applied: CGRect?, from previous: DesktopState) {
        let id = WindowSnapshot.ID(rawValue: request.windowID)
        switch windows[id] {
        case let current? where current.pid == request.pid && current.frame == request.targetFrame:
            let prior = previous.windows[id].flatMap { $0.pid == current.pid ? $0 : nil }
            ledger.settle(request.targetFrame, for: id, applied: applied, restoring: prior.flatMap { previous.ledger.entries[$0.id] })
            switch (applied, prior) {
            case let (frame?, _) where frame != current.frame: _ = move(id, to: frame)
            case let (nil, source?):
                windows[id] = current.with { window in
                    window.frame = source.frame
                    window.spaceID = source.spaceID
                    window.displayID = source.displayID
                }
            default: break
            }
        default: break
        }
    }

    func written(_ requests: [FrameWriteRequest?]) -> [DesktopEffect] {
        let writes = requests.compactMap(\.self)
        return (writes.isEmpty ? [] : [.writeFrames(writes)]) + focusBorder(affecting: Set(writes.map { write in WindowSnapshot.ID(rawValue: write.windowID) }))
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
