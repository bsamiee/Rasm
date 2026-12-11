internal import CoreGraphics
public import WindowLayout
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum FrameHistoryPolicy: Sendable {
    case record
    case recordFrom([CGWindowID: CGRect])
    case skip
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum PlacementTransitions: Sendable {
    // --- [COMMAND_EXECUTION]

    public static func execute(
        _ command: WindowCommand,
        on target: WindowTarget,
        state: inout DesktopState,
        shiftHeld: Bool = false,
        sequenceOriginID: String? = nil,
        triggeredFromScreenChange: Bool = false,
    ) -> [DesktopEffect] {
        switch command {
            case .place(let action):
                applyWindowAction(action, to: target, state: &state)
            case .custom(_, let placement):
                applyWindowAction(.custom(placement: placement), to: target, state: &state)
            case .snapEdge(let edge):
                applyWindowAction(.snapRegion(rect: halfRegion(for: edge)), to: target, state: &state)
            case .cycle(let cycleID, let steps, let reverseOnShift):
                applyCycle(
                    cycleID: cycleID,
                    steps: steps,
                    transition: reverseOnShift && shiftHeld ? .reverse : .advance,
                    sequenceOriginID: sequenceOriginID,
                    triggeredFromScreenChange: triggeredFromScreenChange,
                    target: target,
                    state: &state,
                )
            case .zone(let index):
                ZoneTransitions.snapWindow(target: target, zoneIndices: [index], state: &state)
            case .zoneSpan(let start, let end):
                ZoneTransitions.snapWindowRange(target: target, start: start, end: end, state: &state)
            case .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout,
                .stripMove, .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel:
                TilingTransitions.execute(command, target: target, state: &state)
            case .switcherMove(let direction):
                stepSwitcher(direction: direction, state: &state)
            case .switcherAction(let inlineAction):
                applySwitcherInlineAction(inlineAction, state: &state)
            case .display(let selector):
                moveWindowToDisplay(selector: selector, target: target, state: &state)
            case .space(let selector):
                switchSpace(selector: selector)
            case .system(let systemCommand):
                performSystemCommand(systemCommand, target: target, state: &state)
            case .stash(let edge):
                StashTransitions.stash(target: target, edge: edge, state: &state)
            case .unstash(let edge):
                StashTransitions.unstash(edge: edge, state: &state)
            case .undo:
                undoWindowFrame(target: target, state: &state)
            case .initial:
                restoreInitialFrame(target: target, state: &state)
            case .paired(let primary, let opposite):
                execute(
                    shiftHeld ? opposite : primary,
                    on: target,
                    state: &state,
                    sequenceOriginID: sequenceOriginID,
                    triggeredFromScreenChange: triggeredFromScreenChange,
                )
        }
    }

    // --- [PLACEMENT]

    public static func applyWindowAction(
        _ action: WindowAction,
        to target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            let window = state.resolveWindow(for: target),
            let display = state.display(for: window),
            let frame = resolveActionFrame(action, for: window, on: display, in: state)
        else { return [] }
        return commitWindowFrame(frame, for: window, display: display, lane: .ordinary, state: &state)
    }

    public static func applyGridTileAll(
        in spaceID: UInt64,
        state: inout DesktopState,
        columns: Int? = nil,
    ) -> [DesktopEffect] {
        guard let display = display(for: spaceID, in: state) else { return [] }
        let entries = tileEntries(in: spaceID, on: display, state: state)
        let bounds = display.paddedBounds(using: state.policy.padding)
        let solved = GridTileSolver.tileAll(entries, in: bounds, columns: columns, gap: state.policy.padding.windowGap)
        return commitBatchFrames(solved, display: display, history: .record, state: &state)
    }

    public static func applyCascadeAll(in spaceID: UInt64, state: inout DesktopState) -> [DesktopEffect] {
        guard let display = display(for: spaceID, in: state) else { return [] }
        let entries = tileEntries(in: spaceID, on: display, state: state)
        let solved = GridTileSolver.cascadeAll(entries, in: display.paddedBounds(using: state.policy.padding))
        return commitBatchFrames(solved, display: display, history: .record, state: &state)
    }

    private static func display(for spaceID: UInt64, in state: DesktopState) -> DisplayFrame? {
        if let active = state.activeDisplay, state.activeSpaceByDisplay[active.uuid] == spaceID {
            return active
        }
        if let matched = state.displays.first(where: { display in state.activeSpaceByDisplay[display.uuid] == spaceID }) {
            return matched
        }
        return state.orderedWindows.first { window in window.spaceID == spaceID }.flatMap { window in state.display(for: window) }
    }

    private static func tileEntries(in spaceID: UInt64, on display: DisplayFrame, state: DesktopState) -> [TileEntry<CGWindowID>] {
        state.orderedWindows
            .filter { window in
                window.spaceID == spaceID && window.displayID == display.id && !window.isMinimized && !window.isHidden
                    && state.stash.entries[window.id] == nil
            }
            .map { window in TileEntry(id: window.id, currentFrame: window.frame, minSize: state.policy.minimumWindowSize) }
    }

    static func resolveActionFrame(
        _ action: WindowAction,
        for window: WindowSnapshot,
        on display: DisplayFrame,
        in state: DesktopState,
    ) -> CGRect? {
        let resolvedAction: WindowAction =
            switch action {
                case .fill(let avoiding) where avoiding.isEmpty:
                    .fill(
                        avoiding: state.orderedWindows.filter { candidate in
                            candidate.id != window.id
                                && candidate.spaceID == window.spaceID
                                && candidate.displayID == display.id
                                && !candidate.isMinimized
                                && !candidate.isHidden
                                && state.stash.entries[candidate.id] == nil
                        }.map(\.frame)
                    )
                case .fill, .region, .snapRegion, .sized, .aligned, .custom, .center, .reasonableSize, .maximizeAxis, .move,
                    .resize, .adjustSize, .scaleUniform, .doubleAxis, .halveAxis, .proportional:
                    action
            }
        let entry = state.ledger.entries[window.id]
        return WindowPlacement.resolve(
            resolvedAction,
            in: display.paddedBounds(using: state.policy.padding),
            currentFrame: window.frame,
            initialFrame: entry?.initialFrame,
            lastAppliedFrame: entry?.lastAppliedFrame,
            padding: PlacementPadding(
                windowGap: state.policy.padding.windowGap,
                skipInnerGapForCentering: state.policy.padding.skipInnerGapForCentering,
            ),
            minimumSize: state.policy.minimumWindowSize,
        )?.frame
    }

    static func halfRegion(for edge: LayoutEdge) -> CGRect {
        switch edge {
            case .minX: WindowPlacement.leftHalf
            case .maxX: WindowPlacement.rightHalf
            case .minY: WindowPlacement.topHalf
            case .maxY: WindowPlacement.bottomHalf
        }
    }

    // --- [FRAME_HISTORY]

    static func commitWindowFrame(
        _ frame: CGRect,
        for window: WindowSnapshot,
        display: DisplayFrame,
        lane: WriteLane,
        state: inout DesktopState,
        spaceID: UInt64? = nil,
    ) -> [DesktopEffect] {
        state.ledger = state.ledger.recording(frame, previousFrame: window.frame, for: window.id, in: display)
        state.windows[window.id] = window.with { value in
            value.frame = frame
            value.displayID = display.id
            value.spaceID = spaceID ?? window.spaceID
        }
        let request = FrameWriteRequest(windowID: window.id, pid: window.pid, targetFrame: frame, lane: lane)
        return [.writeFrames([request])] + state.focusBorderEffects(affecting: [window.id])
    }

    static func commitBatchFrames(
        _ frames: [CGWindowID: CGRect],
        display: DisplayFrame,
        history: FrameHistoryPolicy,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let updates = frames.keys.sorted().compactMap { id -> (window: WindowSnapshot, frame: CGRect)? in
            guard let window = state.windows[id], let frame = frames[id] else { return nil }
            return (window, frame)
        }
        state.ledger = updates.reduce(state.ledger) { ledger, update in
            let previous: CGRect? =
                switch history {
                    case .record: update.window.frame
                    case .recordFrom(let origins): origins[update.window.id]
                    case .skip: nil
                }
            guard let origin = previous, origin != update.frame else { return ledger }
            return ledger.recording(update.frame, previousFrame: origin, for: update.window.id, in: display)
        }
        state.windows.merge(
            Dictionary(
                uniqueKeysWithValues: updates.map { update in
                    (
                        update.window.id,
                        update.window.with { window in
                            window.frame = update.frame
                            window.displayID = display.id
                        },
                    )
                }
            )
        ) { _, updated in updated }
        let requests = updates.map { update in
            FrameWriteRequest(windowID: update.window.id, pid: update.window.pid, targetFrame: update.frame)
        }
        return (requests.isEmpty ? [] : [.writeFrames(requests)]) + state.focusBorderEffects(affecting: Set(requests.map(\.windowID)))
    }

    private static func undoWindowFrame(target: WindowTarget, state: inout DesktopState) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target), let currentDisplay = state.display(for: window) else { return [] }
        let stepped = state.ledger.undo(for: window.id)
        state.ledger = stepped.ledger
        guard let frame = stepped.frame else { return [] }
        let display = DisplayFrame.greatestOverlap(for: frame, in: state.displays) ?? currentDisplay
        let spaceID = state.activeSpaceByDisplay[display.uuid] ?? window.spaceID
        state.windows[window.id] = window.with { value in
            value.frame = frame
            value.displayID = display.id
            value.spaceID = spaceID
        }
        return [.writeFrames([FrameWriteRequest(windowID: window.id, pid: window.pid, targetFrame: frame)])]
            + state.focusBorderEffects(affecting: [window.id])
    }

    private static func restoreInitialFrame(target: WindowTarget, state: inout DesktopState) -> [DesktopEffect] {
        guard
            let window = state.resolveWindow(for: target),
            let display = state.display(for: window),
            let initial = state.ledger.initialFrame(for: window.id, mappedTo: display)
        else { return [] }
        return commitWindowFrame(initial, for: window, display: display, lane: .ordinary, state: &state)
    }

    // --- [CYCLE]

    static func stepCycleCommand(
        cycleID: String,
        steps: [WindowCommand],
        transition: CycleTransition,
        windowID: CGWindowID,
        state: inout DesktopState,
        sequenceOriginID: String? = nil,
        triggeredFromScreenChange: Bool = false,
    ) -> WindowCommand? {
        let stepped = state.cycles.stepping(
            key: CycleKey(windowID: windowID, cycleID: cycleID),
            actionIDs: steps.indices.map { index in "\(cycleID)#\(index)" },
            transition: transition,
            sequenceOriginActionID: sequenceOriginID,
            triggeredFromScreenChange: triggeredFromScreenChange,
        )
        state.cycles = stepped.store
        return stepped.selectedIndex.flatMap { index in steps.indices.contains(index) ? steps[index] : nil }
    }

    private static func applyCycle(
        cycleID: String,
        steps: [WindowCommand],
        transition: CycleTransition,
        sequenceOriginID: String?,
        triggeredFromScreenChange: Bool,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target),
            let selectedStep = stepCycleCommand(
                cycleID: cycleID,
                steps: steps,
                transition: transition,
                windowID: window.id,
                state: &state,
                sequenceOriginID: sequenceOriginID,
                triggeredFromScreenChange: triggeredFromScreenChange,
            )
        else { return [] }
        return execute(selectedStep, on: .window(id: window.id), state: &state, triggeredFromScreenChange: triggeredFromScreenChange)
    }

    // --- [DISPLAYS]

    private static func moveWindowToDisplay(
        selector: DisplaySelector,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target), let current = state.display(for: window) else { return [] }
        let ordered = DisplayFrame.zOrdered(state.displays.filter(\.isUsable))
        let clockwise = DisplayFrame.clockwise(ordered, id: \.id, bounds: \.bounds)
        let destination: DisplayFrame? =
            switch selector {
                case .next:
                    clockwise.firstIndex(where: { display in display.id == current.id }).map { clockwise[($0 + 1) % clockwise.count] }
                case .previous:
                    clockwise.firstIndex(where: { display in display.id == current.id }).map { clockwise[($0 + clockwise.count - 1) % clockwise.count] }
                case .direction(let direction):
                    DisplayFrame.directionalTarget(from: current.id, direction: direction, in: ordered)
                case .index(let slot):
                    slot > 0 && ordered.indices.contains(slot - 1) ? ordered[slot - 1] : nil
            }
        guard let destination, destination.id != current.id else { return [] }
        let sourceBounds = current.paddedBounds(using: state.policy.padding)
        let targetBounds = destination.paddedBounds(using: state.policy.padding)
        guard
            let resolved = WindowPlacement.resolve(
                .proportional(from: sourceBounds, to: targetBounds),
                in: targetBounds,
                currentFrame: window.frame,
                minimumSize: state.policy.minimumWindowSize,
            )
        else { return [] }
        state.ledger = state.ledger.retargetingScreen(for: window.id, to: destination)
        return commitWindowFrame(
            resolved.frame,
            for: window,
            display: destination,
            lane: .ordinary,
            state: &state,
            spaceID: state.activeSpaceByDisplay[destination.uuid],
        )
    }

    // --- [SYSTEM_ACTIONS]

    private static func switchSpace(selector: SpaceSelector) -> [DesktopEffect] {
        let nativeTarget: NativeSpaceTarget =
            switch selector {
                case .next: .next
                case .previous: .previous
                case .index(let slot): .space(slot)
            }
        return [.switchNativeSpace(nativeTarget)]
    }

    private static func performSystemCommand(
        _ command: SystemWindowCommand,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target) else { return [] }
        let (windows, action): ([WindowSnapshot], SystemWindowCommand) =
            switch command {
                case .minimizeOthers:
                    (
                        state.orderedWindows.filter { candidate in
                            candidate.id != window.id && candidate.spaceID == window.spaceID && !candidate.isMinimized && !candidate.isHidden
                        }, .minimize,
                    )
                case .fullscreen, .hide, .minimize, .close, .quit:
                    ([window], command)
            }
        return windows.map { candidate in
            .performSystemCommand(windowID: candidate.id, pid: candidate.pid, bundleID: candidate.bundleID, command: action)
        }
    }

    static func focusWindow(_ window: WindowSnapshot, state: inout DesktopState) -> [DesktopEffect] {
        let previousPID = state.focusedWindowID.flatMap { state.windows[$0]?.pid }
        let sameAppHandoff = previousPID == window.pid && state.focusedWindowID != window.id
        state.focusedWindowID = window.id
        state.nextMRURank += 1
        state.windows[window.id] = window.with { value in value.mruRank = -state.nextMRURank }
        let warp: [DesktopEffect] = state.policy.cursorFollowFocus ? [.warpCursor(CGPoint(x: window.frame.midX, y: window.frame.midY))] : []
        return [.focusWindow(windowID: window.id, pid: window.pid, sameAppHandoff: sameAppHandoff)] + state.focusedBorderEffects + warp
    }

    // --- [INTERACTION]

    static func exitCurrentMode(state: inout DesktopState) -> [DesktopEffect] {
        switch state.interactionMode {
            case .idle: []
            case .radial: cancelRadial(state: &state)
            case .dragging: cancelDrag(state: &state)
            case .switcher: cancelSwitcher(state: &state)
            case .zoneEditing: ZoneTransitions.cancelEditing(state: &state)
        }
    }
}
