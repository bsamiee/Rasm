public import CoreGraphics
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
        for spaceID: SpaceID,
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

    public static func reconcileSpace(_ spaceID: SpaceID, state: inout DesktopState) -> [DesktopEffect] {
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
        let assignedRank = isNew ? state.nextCreationRank : (previous?.creationRank ?? state.nextCreationRank)
        if isNew { state.nextCreationRank += 1 }
        let stored = snapshot.updating(creationRank: assignedRank)
        state.windows[stored.id] = stored
        guard isNew else {
            return previous?.frame != stored.frame ? state.focusBorderEffects(affecting: [stored.id]) : []
        }

        let syncEffect: [DesktopEffect] = [.syncWindowNotifications(Array(state.windows.keys).sorted())]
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
                state.windows[windowID] = state.windows[windowID]?.updating(isHidden: true)
                return state.focusedWindowID == windowID ? [.hideFocusBorder] : []

            case .windowShown(let windowID):
                state.windows[windowID] = state.windows[windowID]?.updating(isHidden: false)
                return state.focusBorderEffects(affecting: [windowID])

            case .windowAddedToSpace(let spaceID, let windowID):
                guard let window = state.windows[windowID] else { return [] }
                state.windows[windowID] = window.updating(spaceID: spaceID)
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
                return StashTransitions.handleApplicationActivated(pid: pid, bundleID: nil, state: &state)

            case .missionControlChanged(let active):
                if active {
                    return PlacementTransitions.exitCurrentMode(state: &state) + [.hideFocusBorder, .hideStripEdgePeeks]
                }
                let reconciled = state.activeSpaceID.map { spaceID in reconcileSpace(spaceID, state: &state) } ?? []
                return state.focusedBorderEffects + reconciled

            case .secureInputChanged(let enabled):
                return enabled ? PlacementTransitions.exitCurrentMode(state: &state) : []

            case .windowCreated, .windowMoved, .windowResized, .windowReordered, .windowTitleChanged,
                .applicationUnresponsive, .applicationResponsive:
                return []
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
                candidate.id != draggedWindowID && candidate.spaceID == dragged.spaceID && candidate.frame.contains(cursor)
            })
        else { return [] }
        let spaceID = dragged.spaceID
        let workspace = state.tilingWorkspaces[spaceID] ?? TilingWorkspace()
        let updated: TilingWorkspace<CGWindowID> =
            switch dropZone {
                case .centerSwap:
                    workspace.swapping(draggedWindowID, with: target.id)
                case .centerStack:
                    stackingWindow(draggedWindowID, onto: target.id, in: workspace)
                case .split(let edge):
                    insertingSplitWindow(
                        draggedWindowID,
                        beside: target.id,
                        axis: (edge == .minX || edge == .maxX) ? .horizontal : .vertical,
                        beforeTarget: edge == .minX || edge == .minY,
                        in: workspace,
                    )
            }
        state.tilingWorkspaces[spaceID] = updated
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
            title: "Workspace \(clamped)",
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
            state.windows[windowID] = window.updating(isHidden: true)
            state.focusedWindowID = state.frontmostWindow?.id
            return [
                .parkWindow(windowID: windowID, pid: window.pid, originalFrame: window.frame, displayBounds: bounds, currentSpaceID: activeSpaceID),
                state.focusedBorderOrHideEffect,
            ]
        }
        let revealed = window.updating(isHidden: false)
        state.windows[windowID] = revealed
        return [
            .unparkWindow(windowID: windowID, pid: window.pid, targetSpaceID: activeSpaceID)
        ] + PlacementTransitions.focusWindow(revealed, state: &state)
    }

    // --- [PRIVATE_TILING_OPERATIONS]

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
        return PlacementTransitions.focusWindow(neighbor, state: &state)
    }

    private static func focusStripNeighbor(
        direction: DisplayDirection,
        in strip: StripWorkspace<CGWindowID>,
        spaceID: SpaceID,
        display: DisplayFrame,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard !strip.columns.isEmpty else { return [] }
        let activeIdx = min(max(0, strip.viewport.activeColumnIndex), strip.columns.count - 1)
        switch direction {
            case .left, .right:
                let delta = direction == .left ? -1 : 1
                let nextIndex = min(max(0, activeIdx + delta), strip.columns.count - 1)
                let bounds = display.paddedBounds(using: state.policy.padding)
                let updated = strip.focusingColumn(nextIndex, viewportWidth: bounds.width, gap: state.policy.padding.windowGap)
                state.stripWorkspaces[spaceID] = updated
                let column = updated.columns[nextIndex]
                let memberID = column.members.indices.contains(column.activeMemberIndex) ? column.members[column.activeMemberIndex] : column.members.first
                let focusEffects =
                    memberID.flatMap { id in state.windows[id] }.map { targetWindow in
                        PlacementTransitions.focusWindow(targetWindow, state: &state)
                    } ?? []
                return reconcileSpace(spaceID, state: &state) + focusEffects

            case .up, .down:
                let column = strip.columns[activeIdx]
                guard column.members.count > 1 else { return [] }
                let delta = direction == .up ? -1 : 1
                let nextMemberIndex = min(max(0, column.activeMemberIndex + delta), column.members.count - 1)
                guard nextMemberIndex != column.activeMemberIndex else { return [] }
                let updatedColumns = strip.columns.enumerated().map { index, existing in
                    index == activeIdx
                        ? StripColumn(
                            members: existing.members,
                            id: existing.id,
                            style: existing.style,
                            widthPolicy: existing.widthPolicy,
                            heights: existing.heights,
                            activeMemberIndex: nextMemberIndex,
                        )
                        : existing
                }
                state.stripWorkspaces[spaceID] = StripWorkspace(
                    columns: updatedColumns,
                    viewport: strip.viewport,
                    axisSolveRevision: strip.axisSolveRevision + 1,
                )
                let memberID = column.members[nextMemberIndex]
                let focusEffects =
                    state.windows[memberID].map { targetWindow in
                        PlacementTransitions.focusWindow(targetWindow, state: &state)
                    } ?? []
                return reconcileSpace(spaceID, state: &state) + focusEffects
        }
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

    private static func applyMatchingRules(to window: WindowSnapshot, state: inout DesktopState) -> [DesktopEffect] {
        guard !state.rules.isExcluded(window.bundleID) else { return [] }
        let matchedRules = state.rules.rules.filter { rule in
            (!rule.outcome.isOneShot || !state.consumedOneShotRuleIDs.contains(rule.id))
                && state.rules.matches(rule, target: window.ruleTarget)
        }
        return matchedRules.flatMap { rule in applyRule(rule, to: window, state: &state) }
    }

    private static func applyRule(_ rule: WindowRule, to window: WindowSnapshot, state: inout DesktopState) -> [DesktopEffect] {
        if rule.outcome.isOneShot {
            state.consumedOneShotRuleIDs.insert(rule.id)
        }
        let outcome = rule.outcome
        let opacityEffects: [DesktopEffect] =
            outcome.opacity.map { alpha in
                let clamped = Float(min(max(0.05, alpha), 1.0))
                state.windows[window.id] = state.windows[window.id]?.updating(opacity: clamped)
                return [.setWindowAlpha(windowID: window.id, alpha: clamped)]
            } ?? []
        if let sticky = outcome.stickyAcrossSpaces {
            state.windows[window.id] = state.windows[window.id]?.updating(isSticky: sticky)
        }
        if let manageFloating = outcome.manageFloating {
            let current = state.tilingWorkspaces[window.spaceID] ?? TilingWorkspace()
            state.tilingWorkspaces[window.spaceID] =
                current.floating.contains(window.id) == manageFloating ? current : current.togglingFloating(window.id)
        }
        if let scratchpadName = outcome.scratchpadName, !scratchpadName.isEmpty {
            state.scratchpads[scratchpadName] = window.id
        }
        let spaceEffects: [DesktopEffect] =
            outcome.spaceIndex.map { slot -> [DesktopEffect] in
                let clampedSlot = max(1, slot)
                state.virtualWorkspaces[clampedSlot, default: []].insert(window.id)
                guard clampedSlot != state.activeVirtualWorkspace, state.windows[window.id]?.isSticky != true else {
                    return []
                }
                let bounds = state.display(for: window)?.bounds ?? state.activeDisplay?.bounds ?? .zero
                return [
                    .parkWindow(
                        windowID: window.id,
                        pid: window.pid,
                        originalFrame: window.frame,
                        displayBounds: bounds,
                        currentSpaceID: state.activeSpaceID,
                    )
                ]
            } ?? []
        let displayEffects: [DesktopEffect] =
            outcome.displayIndex.map { slot in
                PlacementTransitions.execute(.display(selector: .index(slot: slot)), on: .window(id: window.id), state: &state)
            } ?? []
        let zoneEffects: [DesktopEffect] =
            outcome.zoneIndex.map { index in
                ZoneTransitions.snapWindow(target: .window(id: window.id), zoneIndices: [index], state: &state)
            } ?? []
        let commandEffects: [DesktopEffect] =
            outcome.command.map { command in
                PlacementTransitions.execute(command, on: .window(id: window.id), state: &state)
            } ?? []
        return opacityEffects + spaceEffects + displayEffects + zoneEffects + commandEffects
    }

    private static func splitAxis(for mode: LayoutMode, frame: CGRect) -> SplitAxis {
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
        return cancelPending + borderEffect + reconcileSpace(spaceID, state: &state)
    }

    private static func rewritingTree(
        removing draggedID: CGWindowID,
        in workspace: TilingWorkspace<CGWindowID>,
        fallbackAxis: SplitAxis = .horizontal,
        _ rewrite: (TilingNode<CGWindowID>) -> TilingNode<CGWindowID>,
    ) -> TilingWorkspace<CGWindowID> {
        let pruned = workspace.removing(draggedID)
        guard let root = pruned.root else {
            return pruned.inserting(draggedID, axis: fallbackAxis)
        }
        return TilingWorkspace(
            root: rewrite(root),
            floating: pruned.floating,
            fullscreen: pruned.fullscreen,
            minimized: pruned.minimized,
            hidden: pruned.hidden,
            frozenFocus: pruned.frozenFocus,
        )
    }

    private static func stackingWindow(
        _ draggedID: CGWindowID,
        onto targetID: CGWindowID,
        in workspace: TilingWorkspace<CGWindowID>,
    ) -> TilingWorkspace<CGWindowID> {
        rewritingTree(removing: draggedID, in: workspace) { root in
            stackInNode(root, draggedID: draggedID, onto: targetID)
        }
    }

    private static func stackInNode(
        _ node: TilingNode<CGWindowID>,
        draggedID: CGWindowID,
        onto targetID: CGWindowID,
    ) -> TilingNode<CGWindowID> {
        switch node {
            case .leaf(let members, let mruOrder, _):
                guard members.contains(targetID) else { return node }
                let updatedMembers = Array((members + [draggedID]).prefix(maxLeafMembers))
                let updatedMRU = [draggedID] + mruOrder.filter { id in id != draggedID }
                return .leaf(members: updatedMembers, mruOrder: updatedMRU, activeIndex: updatedMembers.count - 1)
            case .split(let axis, let ratio, let first, let second):
                return .split(
                    axis: axis,
                    ratio: ratio,
                    first: stackInNode(first, draggedID: draggedID, onto: targetID),
                    second: stackInNode(second, draggedID: draggedID, onto: targetID),
                )
            case .container(let style, let weights, let children, let activeIndex):
                return .container(
                    style: style,
                    weights: weights,
                    children: children.map { child in stackInNode(child, draggedID: draggedID, onto: targetID) },
                    activeIndex: activeIndex,
                )
        }
    }

    private static func insertingSplitWindow(
        _ draggedID: CGWindowID,
        beside targetID: CGWindowID,
        axis: SplitAxis,
        beforeTarget: Bool,
        in workspace: TilingWorkspace<CGWindowID>,
    ) -> TilingWorkspace<CGWindowID> {
        rewritingTree(removing: draggedID, in: workspace, fallbackAxis: axis) { root in
            insertSplitInNode(root, draggedID: draggedID, beside: targetID, axis: axis, beforeTarget: beforeTarget)
        }
    }

    private static func insertSplitInNode(
        _ node: TilingNode<CGWindowID>,
        draggedID: CGWindowID,
        beside targetID: CGWindowID,
        axis: SplitAxis,
        beforeTarget: Bool,
    ) -> TilingNode<CGWindowID> {
        let incoming: TilingNode<CGWindowID> = .leaf(members: [draggedID], mruOrder: [draggedID], activeIndex: 0)
        switch node {
            case .leaf(let members, _, _) where members.contains(targetID):
                return beforeTarget
                    ? .split(axis: axis, ratio: 0.5, first: incoming, second: node)
                    : .split(axis: axis, ratio: 0.5, first: node, second: incoming)
            case .leaf:
                return node
            case .split(let splitAxis, let ratio, let first, let second):
                return second.windowIDs.contains(targetID)
                    ? .split(
                        axis: splitAxis,
                        ratio: ratio,
                        first: first,
                        second: insertSplitInNode(second, draggedID: draggedID, beside: targetID, axis: axis, beforeTarget: beforeTarget),
                    )
                    : .split(
                        axis: splitAxis,
                        ratio: ratio,
                        first: insertSplitInNode(first, draggedID: draggedID, beside: targetID, axis: axis, beforeTarget: beforeTarget),
                        second: second,
                    )
            case .container(let style, let weights, let children, let activeIndex):
                return .container(
                    style: style,
                    weights: weights,
                    children: children.map { child in
                        child.windowIDs.contains(targetID)
                            ? insertSplitInNode(child, draggedID: draggedID, beside: targetID, axis: axis, beforeTarget: beforeTarget)
                            : child
                    },
                    activeIndex: activeIndex,
                )
        }
    }

    private static func managedWindows(on spaceID: SpaceID, in state: DesktopState) -> [WindowSnapshot] {
        state.orderedWindows.filter { window in
            window.spaceID == spaceID && !window.isMinimized && !window.isHidden
        }
    }

    private static func targetSpaceID(for target: WindowTarget, in state: DesktopState) -> SpaceID? {
        state.resolveWindow(for: target)?.spaceID ?? state.activeSpaceID
    }

    private static func displayForSpace(_ spaceID: SpaceID, in state: DesktopState) -> DisplayFrame? {
        state.activeSpaceByDisplay
            .first { _, active in active == spaceID }
            .flatMap { uuid, _ in state.display(uuid: uuid) }
            ?? state.activeDisplay
    }
}
