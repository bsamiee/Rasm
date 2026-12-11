public import CoreGraphics
internal import Foundation
public import WindowLayout
public import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum TilingTransitions: Sendable {
    // --- [COMMAND_EXECUTION]

    public static func execute(
        _ command: WindowCommand,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        switch command {
            case .tileFocus(let direction):
                focusNeighbor(direction: direction, target: target, state: &state)
            case .tileSwap(let direction), .tileMove(let direction):
                swapNeighbor(direction: direction, target: target, state: &state)
            case .tilePromote:
                promoteWindow(target: target, state: &state)
            case .tileToggleFloat:
                toggleFloat(target: target, state: &state)
            case .tileBalance:
                mutateTilingSpace(for: target, state: &state) { workspace in workspace.balancing() }
            case .tileFlatten:
                mutateTilingSpace(for: target, state: &state) { workspace in workspace.flattening() }
            case .tileLayout(let style):
                mutateTilingSpace(for: target, state: &state) { workspace in workspace.settingContainerStyle(style) }
            case .stripMove(let offset):
                mutateStripSpace(for: target, state: &state) { strip in strip.movingActiveColumn(by: offset) }
            case .stripResize(let size):
                mutateStripSpace(for: target, state: &state) { strip in strip.resizingActiveColumn(to: size) }
            case .stripCenter:
                centerStripColumn(target: target, state: &state)
            case .stripToggleTabbed:
                mutateStripSpace(for: target, state: &state) { strip in strip.togglingActiveColumnTabbed() }
            case .stripConsume(let direction):
                mutateStripSpace(for: target, state: &state) { strip in strip.consumingNeighbor(direction: direction) }
            case .stripExpel:
                mutateStripSpace(for: target, state: &state) { strip in strip.expellingActiveMember() }
            case .place, .custom, .cycle, .snapEdge, .zone, .zoneSpan, .switcherMove, .switcherAction,
                .display, .space, .system, .stash, .unstash, .undo, .initial, .paired:
                []
        }
    }

    // --- [MODE_AND_RECONCILIATION]

    public static func setLayoutMode(
        _ mode: LayoutMode,
        for spaceID: UInt64,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        state.layoutModes[spaceID] = mode
        let candidates = managedWindows(on: spaceID, in: state)
        switch mode {
            case .float:
                return [.hideStripEdgePeeks]
            case .bsp, .dwindle, .containers:
                let existing = state.tilingWorkspaces[spaceID] ?? TilingWorkspace()
                let present = Set(existing.root?.windowIDs ?? [])
                let seeded =
                    candidates
                    .filter { window in !present.contains(window.id) && !existing.floating.contains(window.id) }
                    .reduce(existing) { workspace, window in
                        workspace.inserting(window.id, axis: splitAxis(for: mode, frame: window.frame))
                    }
                state.tilingWorkspaces[spaceID] = mode == .containers ? seeded.settingContainerStyle(.tiles) : seeded
                return [.hideStripEdgePeeks] + reconcileSpace(spaceID, state: &state)
            case .strip:
                let existing = state.stripWorkspaces[spaceID] ?? StripWorkspace()
                let present = Set(existing.columns.flatMap(\.members))
                let seeded =
                    candidates
                    .filter { window in !present.contains(window.id) }
                    .reduce(existing) { workspace, window in
                        workspace.insertingColumn(StripColumn(members: [window.id]))
                    }
                state.stripWorkspaces[spaceID] = seeded
                return reconcileSpace(spaceID, state: &state)
        }
    }

    public static func reconcileSpace(_ spaceID: UInt64, state: inout DesktopState) -> [DesktopEffect] {
        guard let display = displayForSpace(spaceID, in: state) else { return [] }
        let bounds = display.paddedBounds(using: state.policy.padding)
        let gap = state.policy.padding.windowGap
        let mode = state.layoutMode(for: spaceID)

        switch mode {
            case .float:
                return [.hideStripEdgePeeks]
            case .bsp, .dwindle, .containers:
                guard let workspace = state.tilingWorkspaces[spaceID], let root = workspace.root else {
                    return [.hideStripEdgePeeks]
                }
                let frames = root.resolveFrames(in: bounds, gap: gap)
                let filtered = frames.filter { id, _ in !workspace.floating.contains(id) }
                return [.hideStripEdgePeeks] + PlacementTransitions.commitBatchFrames(filtered, display: display, history: .skip, state: &state)
            case .strip:
                guard let strip = state.stripWorkspaces[spaceID] else {
                    return [.hideStripEdgePeeks]
                }
                let frames = strip.resolveLayout(in: bounds, gap: gap, columnGap: gap)
                let otherBounds = state.displays.filter { other in other.id != display.id }.map(\.bounds)
                let peekEffect: DesktopEffect = .presentStripEdgePeeks(
                    workspace: strip,
                    displayBounds: display.bounds,
                    otherDisplayBounds: otherBounds,
                    gap: gap,
                )
                return PlacementTransitions.commitBatchFrames(frames, display: display, history: .skip, state: &state) + [peekEffect]
        }
    }

    // --- [WINDOW_LIFECYCLE]

    public static func handleWindowObserved(
        _ snapshot: WindowSnapshot,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let previous = state.windows[snapshot.id]
        let isNew = previous == nil
        let assignedRank = previous?.creationRank ?? state.nextCreationRank
        if isNew { state.nextCreationRank += 1 }
        let stored = snapshot.with { next in next.creationRank = assignedRank }
        state.windows[stored.id] = stored
        if let previous {
            let ruleEffects =
                previous.ruleTarget != stored.ruleTarget
                ? applyMatchingRules(to: stored, state: &state, excluding: previous.ruleTarget)
                : []
            let borderEffects: [DesktopEffect] =
                previous.frame != stored.frame
                    || previous.cornerRadii != stored.cornerRadii || previous.isHidden != stored.isHidden || previous.isMinimized != stored.isMinimized
                ? state.focusBorderEffects(affecting: [stored.id]) : []
            guard previous.spaceID != stored.spaceID else { return ruleEffects + borderEffects }
            state.tilingWorkspaces[previous.spaceID] = state.tilingWorkspaces[previous.spaceID]?.removing(stored.id)
            state.stripWorkspaces[previous.spaceID] = state.stripWorkspaces[previous.spaceID]?.removingWindow(stored.id)
            return ruleEffects + borderEffects + reconcileSpace(previous.spaceID, state: &state)
                + insertIntoActiveWorkspace(windowID: stored.id, state: &state)
        }

        let syncEffect: [DesktopEffect] = [.syncWindowNotifications(state.windows.keys.sorted())]
        let ruleEffects = applyMatchingRules(to: stored, state: &state)
        let activeMonitorEffects = ZoneTransitions.applyNewWindowPolicies(for: stored.id, state: &state)
        let layoutEffects = insertIntoActiveWorkspace(windowID: stored.id, state: &state)
        return syncEffect + ruleEffects + activeMonitorEffects + layoutEffects
    }

    public static func handleWindowServerEvent(
        _ event: WindowServerEvent,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        switch event {
            case .windowDestroyed(let windowID):
                return removeWindow(windowID, state: &state)

            case .windowHidden(let windowID):
                state.windows[windowID] = state.windows[windowID]?.with { next in next.isHidden = true }
                guard state.focusedWindowID == windowID else { return [] }
                state.focusedWindowID = state.frontmostWindow?.id
                return [state.focusedBorderOrHideEffect]

            case .windowShown(let windowID):
                state.windows[windowID] = state.windows[windowID]?.with { next in next.isHidden = false }
                return insertIntoActiveWorkspace(windowID: windowID, state: &state) + state.focusBorderEffects(affecting: [windowID])

            case .windowAddedToSpace(let spaceID, let windowID):
                guard let window = state.windows[windowID] else { return [] }
                state.windows[windowID] = window.with { next in next.spaceID = spaceID }
                return insertIntoActiveWorkspace(windowID: windowID, state: &state)

            case .windowRemovedFromSpace(let spaceID, let windowID):
                let hadWorkspace = state.tilingWorkspaces[spaceID] != nil || state.stripWorkspaces[spaceID] != nil
                state.tilingWorkspaces[spaceID] = state.tilingWorkspaces[spaceID]?.removing(windowID)
                state.stripWorkspaces[spaceID] = state.stripWorkspaces[spaceID]?.removingWindow(windowID)
                return hadWorkspace ? reconcileSpace(spaceID, state: &state) : []

            case .activeSpaceChanged:
                let restored = StashTransitions.restoreDeferredOnSpaceChange(state: &state)
                let reconciled = state.activeSpaceID.map { spaceID in reconcileSpace(spaceID, state: &state) } ?? []
                return restored + reconciled

            case .frontmostApplicationChanged(let pid, _):
                let focused = state.orderedWindows.first { window in
                    window.pid == pid && !window.isHidden && !window.isMinimized
                }
                state.focusedWindowID = focused?.id
                let stashEffects = StashTransitions.handleApplicationActivated(pid: pid, bundleID: focused?.bundleID, state: &state)
                return stashEffects + [state.focusedBorderOrHideEffect]

            case .missionControlChanged(let active):
                if active {
                    return PlacementTransitions.exitCurrentMode(state: &state) + [.hideFocusBorder, .hideStripEdgePeeks]
                }
                let reconciled = state.activeSpaceID.map { spaceID in reconcileSpace(spaceID, state: &state) } ?? []
                return state.focusedBorderEffects + reconciled

            case .secureInputChanged(let enabled):
                return enabled ? PlacementTransitions.exitCurrentMode(state: &state) : []

            case .windowCreated(let windowID):
                return [.syncWindowNotifications(state.windows.keys.sorted())]
                    + insertIntoActiveWorkspace(windowID: windowID, state: &state)

            case .windowMoved(let windowID), .windowResized(let windowID), .windowTitleChanged(let windowID):
                return state.focusBorderEffects(affecting: [windowID])

            case .windowReordered:
                let previous = state.focusedWindowID
                state.focusedWindowID = state.frontmostWindow?.id
                let hideEffects: [DesktopEffect] =
                    previous.flatMap { id in
                        id != state.focusedWindowID && state.stash.entries[id]?.isRevealed == true ? id : nil
                    }.map { StashTransitions.hideWindow($0, state: &state) } ?? []
                return hideEffects + [state.focusedBorderOrHideEffect]

            case .applicationUnresponsive(let pid, _):
                return state.focusedWindowID.flatMap { state.windows[$0]?.pid } == pid ? [.hideFocusBorder] : []

            case .applicationResponsive(let pid, _):
                return state.focusedWindowID.flatMap { state.windows[$0]?.pid } == pid ? state.focusedBorderEffects : []
        }
    }

    public static func applyDropZone(
        _ dropZone: DropZone,
        draggedWindowID: CGWindowID,
        cursor: CGPoint,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            let dragged = state.windows[draggedWindowID],
            let target = state.orderedWindows.first(where: { candidate in
                candidate.id != draggedWindowID && candidate.spaceID == dragged.spaceID
                    && !candidate.isHidden && !candidate.isMinimized && candidate.frame.contains(cursor)
            })
        else { return [] }
        let spaceID = dragged.spaceID
        let workspace = state.tilingWorkspaces[spaceID] ?? TilingWorkspace()
        state.tilingWorkspaces[spaceID] = workspace.applyingDrop(dropZone, dragged: draggedWindowID, onto: target.id)
        return reconcileSpace(spaceID, state: &state)
    }

    // --- [VIRTUAL_WORKSPACES_AND_SCRATCHPADS]

    public static func switchVirtualWorkspace(
        to slot: Int,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let clamped = max(1, slot)
        guard clamped != state.activeVirtualWorkspace else { return [] }
        let previousSlot = state.activeVirtualWorkspace
        let activeDisplayBounds = state.activeDisplay?.bounds ?? .zero
        let activeSpaceID = state.activeSpaceID

        let outgoingIDs =
            state.virtualWorkspaces[previousSlot]
            ?? Set(
                state.windows.values
                    .filter { window in !window.isSticky && !window.isMinimized && !window.isHidden }
                    .map(\.id)
            )
        state.virtualWorkspaces[previousSlot] = outgoingIDs
        state.activeVirtualWorkspace = clamped
        let incomingIDs = state.virtualWorkspaces[clamped] ?? []

        let parkEffects: [DesktopEffect] = outgoingIDs.sorted().compactMap { id in
            guard !incomingIDs.contains(id), let window = state.windows[id], !window.isSticky else { return nil }
            let bounds = state.display(for: window)?.bounds ?? activeDisplayBounds
            return .parkWindow(windowID: id, pid: window.pid, originalFrame: window.frame, displayBounds: bounds, currentSpaceID: activeSpaceID)
        }
        let unparkEffects: [DesktopEffect] = incomingIDs.sorted().compactMap { id in
            guard let window = state.windows[id] else { return nil }
            return .unparkWindow(windowID: id, pid: window.pid, targetSpaceID: activeSpaceID)
        }
        let toast: DesktopEffect = .flashToast(
            title: String(localized: "Workspace \(clamped)"),
            subtitle: nil,
            displayID: state.activeDisplayID,
            duration: state.policy.flashDuration,
        )
        return parkEffects + unparkEffects + [toast]
    }

    public static func toggleScratchpad(
        named name: String,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let windowID = state.scratchpads[name], let window = state.windows[windowID] else {
            return []
        }
        let activeSpaceID = state.activeSpaceID
        if !window.isHidden, state.focusedWindowID == windowID {
            let bounds = state.display(for: window)?.bounds ?? state.activeDisplay?.bounds ?? .zero
            state.windows[windowID] = window.with { next in next.isHidden = true }
            state.focusedWindowID = state.frontmostWindow?.id
            return [
                .parkWindow(windowID: windowID, pid: window.pid, originalFrame: window.frame, displayBounds: bounds, currentSpaceID: activeSpaceID),
                state.focusedBorderOrHideEffect,
            ]
        }
        let revealed = window.with { next in next.isHidden = false }
        state.windows[windowID] = revealed
        return [
            .unparkWindow(windowID: windowID, pid: window.pid, targetSpaceID: activeSpaceID)
        ] + PlacementTransitions.focusWindow(revealed, state: &state)
    }

    // --- [TILING_OPERATIONS]

    private static func focusNeighbor(
        direction: DisplayDirection,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target), let display = state.display(for: window) else {
            return []
        }
        let spaceID = window.spaceID
        if state.layoutMode(for: spaceID) == .strip, let strip = state.stripWorkspaces[spaceID] {
            return focusStripNeighbor(direction: direction, in: strip, spaceID: spaceID, display: display, state: &state)
        }
        guard
            let workspace = state.tilingWorkspaces[spaceID],
            let neighborID = workspace.neighbor(
                of: window.id,
                direction: direction,
                in: display.paddedBounds(using: state.policy.padding),
                gap: state.policy.padding.windowGap,
            ),
            let neighbor = state.windows[neighborID]
        else { return [] }
        state.tilingWorkspaces[spaceID] = workspace.focusingMember(neighborID)
        return PlacementTransitions.focusWindow(neighbor, state: &state)
    }

    private static func focusStripNeighbor(
        direction: DisplayDirection,
        in strip: StripWorkspace<CGWindowID>,
        spaceID: UInt64,
        display: DisplayFrame,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard strip.columns.indices.contains(strip.viewport.activeColumnIndex) else { return [] }
        let bounds = display.paddedBounds(using: state.policy.padding)
        let updated =
            switch direction {
                case .left, .right:
                    strip.focusingColumn(
                        min(max(0, strip.viewport.activeColumnIndex + (direction == .left ? -1 : 1)), strip.columns.count - 1),
                        viewportWidth: bounds.width,
                        gap: state.policy.padding.windowGap,
                        alignment: .onOverflow,
                    )
                case .up, .down: strip.focusingMember(direction: direction)
            }
        guard direction == .left || direction == .right || updated != strip else { return [] }
        let column = updated.columns[updated.viewport.activeColumnIndex]
        guard column.members.indices.contains(column.activeMemberIndex), let window = state.windows[column.members[column.activeMemberIndex]]
        else { return [] }
        state.stripWorkspaces[spaceID] = updated
        let layoutEffects = reconcileSpace(spaceID, state: &state)
        return layoutEffects + PlacementTransitions.focusWindow(state.windows[window.id] ?? window, state: &state)
    }

    private static func swapNeighbor(
        direction: DisplayDirection,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target), let display = state.display(for: window) else {
            return []
        }
        if state.layoutMode(for: window.spaceID) == .strip {
            let offset: Int =
                switch direction {
                    case .left: -1
                    case .right: 1
                    case .up, .down: 0
                }
            return offset == 0
                ? []
                : mutateStripSpace(for: target, state: &state) { strip in strip.movingActiveColumn(by: offset) }
        }
        guard let workspace = state.tilingWorkspaces[window.spaceID] else { return [] }
        let bounds = display.paddedBounds(using: state.policy.padding)
        state.tilingWorkspaces[window.spaceID] = workspace.moving(window.id, direction: direction, in: bounds, gap: state.policy.padding.windowGap)
        return reconcileSpace(window.spaceID, state: &state)
    }

    private static func promoteWindow(target: WindowTarget, state: inout DesktopState) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target), let workspace = state.tilingWorkspaces[window.spaceID] else {
            return []
        }
        state.tilingWorkspaces[window.spaceID] = workspace.promoting(window.id)
        return reconcileSpace(window.spaceID, state: &state)
    }

    private static func toggleFloat(target: WindowTarget, state: inout DesktopState) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target) else { return [] }
        let workspace = state.tilingWorkspaces[window.spaceID] ?? TilingWorkspace()
        state.tilingWorkspaces[window.spaceID] = workspace.togglingFloating(window.id)
        return reconcileSpace(window.spaceID, state: &state)
    }

    private static func mutateTilingSpace(
        for target: WindowTarget,
        state: inout DesktopState,
        _ transform: (TilingWorkspace<CGWindowID>) -> TilingWorkspace<CGWindowID>,
    ) -> [DesktopEffect] {
        guard let spaceID = targetSpaceID(for: target, in: state), let workspace = state.tilingWorkspaces[spaceID] else {
            return []
        }
        state.tilingWorkspaces[spaceID] = transform(workspace)
        return reconcileSpace(spaceID, state: &state)
    }

    private static func mutateStripSpace(
        for target: WindowTarget,
        state: inout DesktopState,
        _ transform: (StripWorkspace<CGWindowID>) -> StripWorkspace<CGWindowID>,
    ) -> [DesktopEffect] {
        guard let spaceID = targetSpaceID(for: target, in: state), let strip = state.stripWorkspaces[spaceID] else {
            return []
        }
        state.stripWorkspaces[spaceID] = transform(strip)
        return reconcileSpace(spaceID, state: &state)
    }

    private static func centerStripColumn(target: WindowTarget, state: inout DesktopState) -> [DesktopEffect] {
        guard
            let spaceID = targetSpaceID(for: target, in: state),
            let strip = state.stripWorkspaces[spaceID],
            let display = displayForSpace(spaceID, in: state)
        else { return [] }
        let bounds = display.paddedBounds(using: state.policy.padding)
        state.stripWorkspaces[spaceID] = strip.centeringActiveColumn(viewportWidth: bounds.width, gap: state.policy.padding.windowGap)
        return reconcileSpace(spaceID, state: &state)
    }

    private static func applyMatchingRules(
        to window: WindowSnapshot,
        state: inout DesktopState,
        excluding previous: RuleTarget? = nil,
    ) -> [DesktopEffect] {
        guard !state.rules.isExcluded(window.bundleID) else { return [] }
        let matchedRules = state.rules.rules.filter { rule in
            (!rule.outcome.isOneShot || !state.consumedOneShotRuleIDs.contains(rule.id))
                && state.rules.matches(rule, target: window.ruleTarget)
                && !(previous.map { target in state.rules.matches(rule, target: target) } ?? false)
        }
        return matchedRules.flatMap { rule in applyRule(rule, to: window, state: &state) }
    }

    private static func applyRule(_ rule: WindowRule, to window: WindowSnapshot, state: inout DesktopState) -> [DesktopEffect] {
        let outcome = rule.outcome
        if outcome.isOneShot { state.consumedOneShotRuleIDs.insert(rule.id) }
        let opacity = outcome.opacity.map { Float(min(max(0.05, $0), 1.0)) }
        state.windows[window.id] = state.windows[window.id]?.with { next in
            next.opacity = opacity ?? next.opacity
            next.isSticky = outcome.stickyAcrossSpaces ?? next.isSticky
        }
        if let floating = outcome.manageFloating {
            let current = state.tilingWorkspaces[window.spaceID] ?? TilingWorkspace()
            state.tilingWorkspaces[window.spaceID] =
                current.floating.contains(window.id) == floating ? current : current.togglingFloating(window.id)
        }
        if let name = outcome.scratchpadName, !name.isEmpty { state.scratchpads[name] = window.id }
        let slot = outcome.spaceIndex.map { max(1, $0) }
        if let slot { state.virtualWorkspaces[slot, default: []].insert(window.id) }
        let opacityEffects: [DesktopEffect] = opacity.map { [.setWindowAlpha(windowID: window.id, alpha: $0)] } ?? []
        let spaceEffects: [DesktopEffect] =
            if let slot, slot != state.activeVirtualWorkspace, state.windows[window.id]?.isSticky != true {
                [
                    .parkWindow(
                        windowID: window.id,
                        pid: window.pid,
                        originalFrame: window.frame,
                        displayBounds: state.display(for: window)?.bounds ?? state.activeDisplay?.bounds ?? .zero,
                        currentSpaceID: state.activeSpaceID,
                    )
                ]
            } else {
                []
            }
        let commands: [WindowCommand] = [
            outcome.displayIndex.map { .display(selector: .index(slot: $0)) },
            outcome.zoneIndex.map { .zone(index: $0) },
            outcome.command,
        ].compactMap(\.self)
        let commandEffects = commands.flatMap { command in
            PlacementTransitions.execute(command, on: .window(id: window.id), state: &state)
        }
        return opacityEffects + spaceEffects + commandEffects
    }

    private static func splitAxis(for mode: LayoutMode, frame: CGRect) -> LayoutAxis {
        mode == .dwindle ? TilingWorkspace<CGWindowID>.smartSplitAxis(for: frame) : .horizontal
    }

    private static func insertIntoActiveWorkspace(windowID: CGWindowID, state: inout DesktopState) -> [DesktopEffect] {
        guard let window = state.windows[windowID], !window.isMinimized, !window.isHidden else { return [] }
        let mode = state.layoutMode(for: window.spaceID)
        switch mode {
            case .float:
                return []
            case .bsp, .dwindle, .containers:
                let current = state.tilingWorkspaces[window.spaceID] ?? TilingWorkspace()
                guard !current.floating.contains(windowID), current.root?.windowIDs.contains(windowID) != true else {
                    return []
                }
                let inserted = current.inserting(windowID, beside: state.focusedWindowID, axis: splitAxis(for: mode, frame: window.frame))
                state.tilingWorkspaces[window.spaceID] = mode == .containers ? inserted.settingContainerStyle(.tiles) : inserted
                return reconcileSpace(window.spaceID, state: &state)
            case .strip:
                let current = state.stripWorkspaces[window.spaceID] ?? StripWorkspace()
                guard !current.columns.flatMap(\.members).contains(windowID) else { return [] }
                state.stripWorkspaces[window.spaceID] = current.insertingColumn(StripColumn(members: [windowID]))
                return reconcileSpace(window.spaceID, state: &state)
        }
    }

    private static func removeWindow(_ windowID: CGWindowID, state: inout DesktopState) -> [DesktopEffect] {
        let removed = state.windows.removeValue(forKey: windowID)
        state.ledger = state.ledger.removing(windowID)
        let unstashed = state.stash.unstashing(windowID)
        state.stash = unstashed.ledger.clearingPersistedCommand(for: windowID)
        let cancelPending: [DesktopEffect] = state.pendingStashReveals.remove(windowID) != nil ? [.cancelStashReveal(windowID: windowID)] : []
        state.deferredUnstashFrames.removeValue(forKey: windowID)
        state.zoneTabs = state.zoneTabs.compactMapValues { group in group.removing(windowID) }
        state.virtualWorkspaces = state.virtualWorkspaces.mapValues { ids in ids.subtracting([windowID]) }
        state.scratchpads = state.scratchpads.filter { _, id in id != windowID }

        let wasFocused = state.focusedWindowID == windowID
        if wasFocused {
            state.focusedWindowID = state.frontmostWindow?.id
        }
        let borderEffect: [DesktopEffect] = wasFocused ? [state.focusedBorderOrHideEffect] : []

        guard let spaceID = removed?.spaceID else { return cancelPending + borderEffect }
        state.tilingWorkspaces[spaceID] = state.tilingWorkspaces[spaceID]?.removing(windowID)
        state.stripWorkspaces[spaceID] = state.stripWorkspaces[spaceID]?.removingWindow(windowID)
        return cancelPending + borderEffect + [.syncWindowNotifications(state.windows.keys.sorted())]
            + reconcileSpace(spaceID, state: &state)
    }

    private static func managedWindows(on spaceID: UInt64, in state: DesktopState) -> [WindowSnapshot] {
        state.orderedWindows.filter { window in
            window.spaceID == spaceID && !window.isMinimized && !window.isHidden
        }
    }

    private static func targetSpaceID(for target: WindowTarget, in state: DesktopState) -> UInt64? {
        state.resolveWindow(for: target)?.spaceID ?? state.activeSpaceID
    }

    private static func displayForSpace(_ spaceID: UInt64, in state: DesktopState) -> DisplayFrame? {
        state.activeSpaceByDisplay
            .first { _, active in active == spaceID }
            .flatMap { uuid, _ in state.display(uuid: uuid) }
    }
}
