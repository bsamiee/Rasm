internal import CasePathsCore
internal import CoreGraphics
internal import Foundation
internal import SwiftUI
internal import Tagged
internal import Desktop
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct TileDropPlan: Equatable, Sendable {
    let workspace: LogicalWorkspaceKey
    let windowID: WindowSnapshot.ID
    let targetID: WindowSnapshot.ID
    let zone: DropZone
    let display: DisplayFrame
    let targetFrame: CGRect
    let previewFrame: CGRect
    let previous: LogicalWorkspace.Layout
    let next: LogicalWorkspace.Layout
    let nextStripColumn: UInt64
}

struct SplitResizePlan: Equatable, Sendable {
    let workspace: LogicalWorkspaceKey
    let windowID: WindowSnapshot.ID
    let original: TilingWorkspace<WindowSnapshot.ID>
    let dividers: [TilingNode<WindowSnapshot.ID>.Divider]
    let initialCursor: CGPoint
}

struct StripMotion: Equatable, Sendable {
    let revision: UInt64
    let from: ViewportState
    let to: ViewportState
    let initialVelocity: Double
    let dynamics: StripDynamicsPolicy
    let duration: Double
    let focusAtEnd: WindowSnapshot.ID?

    func viewport(at elapsed: Double) -> ViewportState {
        let sample = dynamics.spring(displacement: from.viewOffset - to.viewOffset, velocity: initialVelocity, at: elapsed)
        return ViewportState(activeColumnIndex: from.activeColumnIndex, viewOffset: to.viewOffset + sample.displacement)
    }
}

struct StripSwipeState: Equatable, Sendable {
    let deviceID: UInt64
    let workspace: LogicalWorkspaceKey
    let initialViewport: ViewportState
    let originCentroid: CGPoint
    let tracker: SwipeVelocityTracker
    let initialVelocity: Double
}

extension DesktopState {
    // --- [COMMANDS]

    mutating func tile(_ command: WindowCommand, on target: WindowTarget) -> [DesktopEffect] {
        let resolved: WindowSnapshot? =
            switch target {
            case .focused: focusedWindowID.flatMap { id in windows[id] }
            case .window, .frontmost, .underCursor, .application: resolveWindow(for: target)
            }
        let window = resolved.flatMap { window in isProjectedVisible(window) && !window.isFullscreen ? window : nil }
        let key = window.flatMap { window in workspaceKey(for: window) } ?? workspaceKey(for: activeSpaceID)
        return key.map { key in tile(command, window: window, in: key) } ?? []
    }

    private mutating func tile(_ command: WindowCommand, window: WindowSnapshot?, in key: LogicalWorkspaceKey) -> [DesktopEffect] {
        switch projection(for: key) {
        case let shown? where isWorkspaceVisible(key):
            let id = window?.id
            let gap = policy.padding.windowGap
            let mode = layoutWorkspaces[key]?.mode ?? policy.defaultLayoutMode
            switch (command, id, mode) {
            case let (.tileFocus(direction), id?, _): return layoutNeighbor(of: id, direction: direction, in: shown).map { neighbor in selectLayoutMember(neighbor) } ?? []
            case let (.tileMove(direction), id?, .strip):
                return shown.strip?.adjacent(to: id, direction: direction).map { neighbor in editStrip(in: key) { strip in strip.moving(id, past: neighbor, direction: direction) } } ?? []
            case let (.tileSwap(direction), id?, .strip):
                return shown.strip?.adjacent(to: id, direction: direction).map { neighbor in editStrip(in: key) { strip in strip.swapping(id, with: neighbor) } } ?? []
            case let (.tileMove(direction), id?, _):
                return shown.tree?.neighbor(of: id, direction: direction, includingTabs: false).map { neighbor in
                    editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.moving(id, past: neighbor, direction: direction) }
                } ?? []
            case let (.tileSwap(direction), id?, _):
                return shown.tree?.neighbor(of: id, direction: direction, includingTabs: false).map { neighbor in
                    editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.applyingDrop(.centerSwap, dragged: id, onto: neighbor) }
                } ?? []
            case let (.tilePromote, id?, .strip): return editStrip(in: key) { strip in strip.focusing(id).movingActiveColumn(by: -strip.columns.count) }
            case let (.tilePromote, id?, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.promoting(id) }
            case let (.tileToggleFloat, id?, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.togglingFloating(id) }
            case (.tileBalance, _, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.balancing() }
            case (.tileFlatten, _, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.flattening() }
            case let (.tileLayout(style), member, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.settingContainerStyle(style, containing: member) }
            case let (.stripMove(offset), _, .strip): return editStrip(in: key) { strip in strip.movingActiveColumn(by: offset) }
            case let (.stripResize(size), _, .strip): return editStrip(in: key) { strip in strip.resizingActiveColumn(to: size) }
            case (.stripCenter, _, .strip): return moveStrip(in: key, to: shown.strip?.centeringActiveColumn(viewportWidth: shown.viewportLength, gap: gap), focusing: false)
            case (.stripToggleTabbed, _, .strip): return editStrip(in: key) { strip in strip.togglingActiveColumnTabbed() }
            case let (.stripConsume(direction), _, .strip): return editStrip(in: key) { strip in strip.consumingNeighbor(direction: direction) }
            case (.stripExpel, _, .strip):
                return editLayout(in: key) { workspace in
                    let columnID = workspace.allocateColumnID()
                    workspace.strip = workspace.strip.expellingActiveMember(columnID: columnID)
                }
            case (.tileFocus, nil, _), (.tileMove, nil, _), (.tileSwap, nil, _), (.tilePromote, nil, _), (.tileToggleFloat, nil, _), (.stripMove, _, _), (.stripResize, _, _), (.stripCenter, _, _),
                (.stripToggleTabbed, _, _), (.stripConsume, _, _), (.stripExpel, _, _), (.place, _, _), (.custom, _, _), (.cycle, _, _), (.snapEdge, _, _), (.zone, _, _), (.zoneSpan, _, _),
                (.switcherMove, _, _), (.switcherAction, _, _), (.switcherOpen, _, _), (.editZones, _, _), (.zones, _, _), (.workspace, _, _), (.display, _, _), (.space, _, _), (.system, _, _),
                (.stash, _, _), (.unstash, _, _), (.undo, _, _), (.initial, _, _), (.paired, _, _), (.tileAll, _, _), (.cascadeAll, _, _):
                return []
            }
        case .some, nil: return []
        }
    }

    private func layoutNeighbor(of id: WindowSnapshot.ID, direction: DisplayDirection, in shown: WorkspaceProjection) -> WindowSnapshot.ID? {
        let tiled = shown.strip?.adjacent(to: id, direction: direction) ?? shown.tree?.neighbor(of: id, direction: direction)
        let frames = shown.frames.merging(shown.floatingFrames) { tiled, _ in tiled }
        return tiled
            ?? frames[id].flatMap { source in
                let step = direction.step
                return orderedWindows.compactMap { window in frames[window.id].map { frame in (window.id, CGVector(dx: frame.midX - source.midX, dy: frame.midY - source.midY)) } }.filter {
                    candidate in candidate.1.dx * CGFloat(step.dx) + candidate.1.dy * CGFloat(step.dy) > 0.5
                }.min { lhs, rhs in hypot(lhs.1.dx, lhs.1.dy) < hypot(rhs.1.dx, rhs.1.dy) }?.0
            }
    }

    mutating func selectLayoutMember(_ id: WindowSnapshot.ID) -> [DesktopEffect] {
        switch (windows[id], windows[id].flatMap { window in workspaceKey(for: window) }) {
        case let (window?, key?) where window.isVisible && isWorkspaceVisible(key):
            let shown = projection(for: key)
            switch (shown?.frames[id], shown?.floatingFrames[id], shown?.backgroundTabs[id], shown?.offscreen.contains(id)) {
            case (_?, _, _, _), (_, _?, _, _), (_, _, _?, _), (_, _, _, true?):
                layoutWorkspaces[key]?.stripMotion = nil
                let changed = rememberLayoutFocus(id, in: key)
                return changed || focusedWindowID != id ? reconcile(key, focusing: id) : []
            case (_, _, _, _): return []
            }
        case (_, _): return []
        }
    }

    // --- [DRAG_PLANS]

    func tileDrop(_ zone: DropZone, dragging windowID: WindowSnapshot.ID, at cursor: CGPoint) -> TileDropPlan? {
        windows[windowID].flatMap { window in isProjectedVisible(window) && !window.isFullscreen && stash.entries[windowID] == nil ? window : nil }.flatMap { window in
            workspaceKey(for: window).flatMap { key in
                let shown = isWorkspaceVisible(key) ? projection(for: key) : nil
                return shown.flatMap { shown in
                    let hit = orderedWindows.first { other in other.id != windowID && shown.frames[other.id]?.contains(cursor) == true }
                    return hit.flatMap { target in layoutWorkspaces[key].flatMap { workspace in tileDrop(zone, dragging: windowID, onto: target.id, on: shown, in: key, from: workspace) } }
                }
            }
        }
    }

    private func tileDrop(
        _ zone: DropZone, dragging windowID: WindowSnapshot.ID, onto targetID: WindowSnapshot.ID, on shown: WorkspaceProjection, in key: LogicalWorkspaceKey, from workspace: LogicalWorkspace
    ) -> TileDropPlan? {
        let gap = policy.padding.windowGap
        var next = workspace
        let destination: CGRect?
        switch (shown.tree, shown.strip) {
        case (let tree?, nil):
            switch workspace.tiling.dropping(zone, dragged: windowID, onto: targetID) {
            case .changed(let tiling):
                next.tiling = tiling
                let eligible = Set(tree.windowIDs).union([windowID])
                destination = tiling.inhabited(by: eligible.contains)?.resolveFrames(in: shown.bounds, gap: gap, minimumSize: policy.minimumWindowSize)[windowID]
            case .unchanged, .refused: return nil
            }
        case (nil, let strip?):
            let original = workspace.strip.oriented(on: shown.primaryAxis, viewportLength: shown.viewportLength, gap: gap)
            let columnID = next.allocateColumnID()
            let edited = original.dropping(zone, dragging: windowID, onto: targetID, newColumnID: columnID, stackLimit: policy.maximumTileStack)
            switch edited == original || (zone == .centerSwap && workspace.tiling.floating.contains(windowID)) {
            case true: return nil
            case false:
                next.tiling = workspace.tiling.floating.contains(windowID) ? workspace.tiling.togglingFloating(windowID) : workspace.tiling
                next.strip = edited.focusingColumn(edited.viewport.activeColumnIndex, viewportWidth: shown.viewportLength, gap: gap)
                let eligible = Set(strip.columns.flatMap(\.members)).union([windowID])
                destination = next.strip.retaining(eligible.contains, viewportWidth: shown.viewportLength, gap: gap).resolveLayout(in: shown.bounds, gap: gap, columnGap: gap)[windowID]
            }
        case (_, _): return nil
        }
        return destination.flatMap { frame in
            shown.frames[targetID].map { targetFrame in
                TileDropPlan(
                    workspace: key, windowID: windowID, targetID: targetID, zone: zone, display: shown.display, targetFrame: targetFrame, previewFrame: frame, previous: workspace.layout,
                    next: next.layout, nextStripColumn: next.nextStripColumn)
            }
        }
    }

    mutating func drop(_ plan: TileDropPlan) -> [DesktopEffect] {
        let available = projection(for: plan.workspace)?.frames[plan.targetID] == plan.targetFrame
        let source = windows[plan.windowID].flatMap { window in isProjectedVisible(window) && !window.isFullscreen ? workspaceKey(for: window) : nil }
        return switch (available, source == plan.workspace, layoutWorkspaces[plan.workspace]?.layout == plan.previous) {
        case (true, true, true) where isWorkspaceVisible(plan.workspace):
            editLayout(in: plan.workspace, focusing: plan.windowID) { workspace in
                workspace.layout = plan.next
                workspace.nextStripColumn = plan.nextStripColumn
            }
        case (_, _, _): []
        }
    }

    func splitResize(at cursor: CGPoint, for windowID: WindowSnapshot.ID, touching edges: Set<DisplayDirection> = []) -> SplitResizePlan? {
        windows[windowID].flatMap { window in
            workspaceKey(for: window).flatMap { key in
                let gap = policy.padding.windowGap
                let minimum = policy.minimumWindowSize
                switch (isWorkspaceVisible(key), layoutWorkspaces[key], projection(for: key)) {
                case let (true, workspace?, shown?) where shown.frames[windowID] != nil:
                    let dividers = DisplayDirection.allCases.filter { edge in edges.isEmpty || edges.contains(edge) }.compactMap { edge in
                        shown.tree?.divider(at: cursor, in: shown.bounds, gap: gap, minimumSize: minimum, for: windowID, touching: edge)
                    }
                    return dividers.isEmpty ? nil : SplitResizePlan(workspace: key, windowID: windowID, original: workspace.tiling, dividers: dividers, initialCursor: cursor)
                case (_, _, _): return nil
                }
            }
        }
    }

    mutating func resizeSplit(_ plan: SplitResizePlan, to cursor: CGPoint) -> [DesktopEffect] {
        switch (isWorkspaceVisible(plan.workspace), windows[plan.windowID]?.isVisible) {
        case (true, true?):
            return editLayout(in: plan.workspace, includingDragged: true, recordingHistory: false) { workspace in
                workspace.tiling = plan.dividers.reduce(workspace.tiling) { tiling, divider in tiling.resizing(divider, to: cursor, from: plan.initialCursor) }
            }
        case (_, _): return []
        }
    }

    mutating func cancelSplitResize(_ plan: SplitResizePlan) -> [DesktopEffect] {
        editLayout(in: plan.workspace, includingDragged: true, recordingHistory: false) { workspace in
            workspace.tiling = plan.dividers.reduce(workspace.tiling) { tiling, divider in tiling.restoring(divider, from: plan.original) }
        }
    }

    mutating func finishSplitResize(_ plan: SplitResizePlan, at cursor: CGPoint) -> [DesktopEffect] {
        let effects = resizeSplit(plan, to: cursor)
        let depth = ledger.undoDepth
        _ = layoutWorkspaces[plan.workspace].map { current in
            let before = plan.dividers.reduce(current.tiling) { tiling, divider in tiling.restoring(divider, from: plan.original) }
            switch before == current.tiling {
            case true: break
            case false:
                var previous = current.layout
                previous.tiling = before
                layoutWorkspaces[plan.workspace]?.record(before: previous, depth: depth)
            }
        }
        return effects
    }

    // --- [LAYOUT]

    mutating func setLayoutMode(_ mode: LayoutMode, for spaceID: Tagged<Space, UInt64>) -> [DesktopEffect] {
        workspaceKey(for: spaceID).map { key in
            var workspace = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
            let before = workspace.layout
            workspace.mode = mode
            workspace.stripMotion = nil
            _ = before.mode != mode ? workspace.record(before: before, depth: ledger.undoDepth) : ()
            layoutWorkspaces[key] = workspace
            seed(workspaceMembers(key), in: key)
            let selected = mode == .strip ? layoutWorkspaces[key]?.strip.activeMember : nil
            let changed = selected.map { id in rememberLayoutFocus(id, in: key) } == true || before != layoutWorkspaces[key]?.layout
            return changed ? reconcile(key, focusing: selected) : []
        } ?? []
    }

    mutating func rewindWorkspaceLayout(_ direction: LayoutHistoryDirection) -> [DesktopEffect] {
        workspaceKey(for: activeSpaceID).flatMap { key in
            layoutWorkspaces[key].map { current in
                var next = current
                switch next.step(direction) {
                case false: return []
                case true:
                    next.stripMotion = nil
                    layoutWorkspaces[key] = next
                    seed(workspaceMembers(key), in: key)
                    return reconcile(key, focusing: next.focused)
                }
            }
        } ?? []
    }

    mutating func reconcile(_ spaceID: Tagged<Space, UInt64>?) -> [DesktopEffect] { workspaceKey(for: spaceID).map { key in reconcile(key) } ?? [] }

    mutating func reconcileVisibleWorkspaces() -> [DesktopEffect] {
        displays.compactMap { display in activeSpaceByDisplay[display.uuid].map { _ in workspaceKey(on: surfaceKey(for: display)) } }.flatMap { key in reconcile(key) }
    }

    mutating func reconcile(_ key: LogicalWorkspaceKey, focusing member: WindowSnapshot.ID? = nil, includingDragged: Bool = false) -> [DesktopEffect] {
        switch projection(for: key) {
        case let shown? where isWorkspaceVisible(key):
            let background = windows.values.filter { window in
                let home = windowMembership[window.id]
                return home?.surface == key.surface && home != key && !window.isSticky && !scratchpads.values.contains(window.id) && window.isVisible && !window.isFullscreen
            }.map(\.id)
            let shouldPark = shown.temporarilyParked.union(background)
            let parkedHere = layoutParkedWindows.filter { id in windowMembership[id]?.surface == key.surface && !scratchpads.values.contains(id) }
            let unparked: [DesktopEffect] = parkedHere.subtracting(shouldPark).sorted().map { id in .unparkWindow(windowID: id, targetSpaceID: key.surface.spaceID) }
            let parked = shouldPark.subtracting(parkedHere).sorted().compactMap { id in windows[id] }.map(parking)
            let dragging = includingDragged ? nil : interactionMode[case: \.dragging]?.windowID
            let frames = shown.frames.filter { id, _ in id != dragging }
            let writes = commitFrames(frames, on: shown.display, history: .skip)
            let selection = member.flatMap { id in shouldPark.contains(id) || shown.nativeTabs.contains(id) ? nil : id }
            let focused = selection == nil || selection == focusedWindowID ? [] : focus(selection)
            return unparked + writes + focused + parked + [.refreshWorkspaceNavigation(key)]
        case .some, nil: return []
        }
    }

    private mutating func editLayout(
        in key: LogicalWorkspaceKey, focusing member: WindowSnapshot.ID? = nil, includingDragged: Bool = false, recordingHistory: Bool = true, _ edit: (inout LogicalWorkspace) -> Void
    ) -> [DesktopEffect] {
        let previous = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
        var next = previous
        edit(&next)
        switch next == previous {
        case true: return []
        case false:
            _ = recordingHistory && next.layout != previous.layout ? next.record(before: previous.layout, depth: ledger.undoDepth) : ()
            layoutWorkspaces[key] = next
            _ = member.map { id in rememberLayoutFocus(id, in: key) }
            return reconcile(key, focusing: member, includingDragged: includingDragged)
        }
    }

    private mutating func editStrip(in key: LogicalWorkspaceKey, _ edit: (StripWorkspace<WindowSnapshot.ID>) -> StripWorkspace<WindowSnapshot.ID>) -> [DesktopEffect] {
        let shown = projection(for: key)
        let width = shown?.viewportLength ?? 0
        let gap = policy.padding.windowGap
        return layoutWorkspaces[key].map { previous in
            let strip = previous.strip.oriented(on: shown?.primaryAxis ?? previous.strip.axis, viewportLength: width, gap: gap)
            let edited = edit(strip)
            return edited == previous.strip
                ? []
                : editLayout(in: key, focusing: edited.activeMember) { workspace in
                    workspace.stripMotion = nil
                    workspace.strip = edited.focusingColumn(edited.viewport.activeColumnIndex, viewportWidth: width, gap: gap)
                }
        } ?? []
    }

    mutating func seed(_ arrivals: [WindowSnapshot], in key: LogicalWorkspaceKey) {
        var workspace = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
        let mode = workspace.mode ?? policy.defaultLayoutMode
        let gap = policy.padding.windowGap
        let shown = projection(for: key)
        let existing = Set(workspace.strip.columns.flatMap(\.members))
        let candidates = arrivals.filter { window in window.isVisible && !window.isFullscreen && !window.isSticky && !scratchpads.values.contains(window.id) }
        arrivals.filter { window in windowMembership[window.id] == nil }.forEach { window in windowMembership[window.id] = key }
        switch mode {
        case .float: break
        case .bsp, .dwindle, .containers:
            let focused = workspace.focused
            workspace.tiling = candidates.filter { candidate in workspace.tiling.root?.contains(candidate.id) != true }.reduce(workspace.tiling) { tiling, window in
                let anchor = focused ?? tiling.inhabited { _ in true }?.windowIDs.last
                let frame = anchor.flatMap { id in shown?.frames[id] ?? windows[id]?.frame } ?? shown?.bounds ?? window.frame
                let next = tiling.inserting(window.id, beside: anchor, axis: LayoutAxis(splitting: frame))
                switch (mode, next.root) {
                case (.containers, .split), (.containers, .leaf): return next.settingContainerStyle(.tiles)
                case (_, _): return next
                }
            }
        case .strip:
            _ = shown.map { shown in workspace.strip = workspace.strip.oriented(on: shown.primaryAxis, viewportLength: shown.viewportLength, gap: gap) }
            let fresh = candidates.filter { window in !existing.contains(window.id) }
            fresh.forEach { window in
                let columnID = workspace.allocateColumnID()
                workspace.strip = workspace.strip.insertingColumn(StripColumn(members: [window.id], id: columnID))
            }
            _ = shown.map { shown in workspace.strip = workspace.strip.focusingColumn(workspace.strip.viewport.activeColumnIndex, viewportWidth: shown.viewportLength, gap: gap) }
        }
        layoutWorkspaces[key] = workspace
    }

    // --- [STRIP_CAMERA]

    mutating func beginStripSwipe(_ gesture: TrackpadGestureEvent, sign: Double) -> [DesktopEffect] {
        _ = workspaceKey(for: activeSpaceID).flatMap { key in
            projection(for: key).flatMap { shown in
                shown.strip.flatMap { strip in strip.columns.isEmpty ? nil : strip }.flatMap { strip in
                    switch gesture.kind {
                    case .swipe(let direction, _) where direction.axis == strip.axis:
                        return layoutWorkspaces[key].map { workspace in
                            layoutWorkspaces[key]?.stripMotion = nil
                            let camera = workspace.strip.oriented(on: strip.axis, viewportLength: shown.viewportLength, gap: policy.padding.windowGap)
                            layoutWorkspaces[key]?.strip = camera
                            interactionMode = .swiping(
                                StripSwipeState(
                                    deviceID: gesture.deviceID, workspace: key, initialViewport: camera.viewport, originCentroid: gesture.centroid,
                                    tracker: SwipeVelocityTracker(policy: policy.stripDynamics).recording(position: 0, at: gesture.timestamp / .seconds(1)),
                                    initialVelocity: sign * gesture.velocity * shown.viewportLength))
                        }
                    case .swipe, .pinch, .rotation: return nil
                    }
                }
            }
        }
        return []
    }

    mutating func steerStrip(_ swipe: StripSwipeState, with gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        let projected = isWorkspaceVisible(swipe.workspace) && gesture.deviceID == swipe.deviceID ? projection(for: swipe.workspace) : nil
        switch (gesture.kind, gesture.phase, projected) {
        case (.swipe(let direction, _), .began, let shown?) where direction.axis == shown.strip?.axis: return []
        case (.swipe(let direction, _), .changed, let shown?) where direction.axis == shown.strip?.axis: return dragStrip(swipe, to: gesture, over: shown)
        case (.swipe(let direction, _), .ended, let shown?) where direction.axis == shown.strip?.axis:
            let velocity = swipe.tracker.velocity(releasedAt: gesture.timestamp / .seconds(1), fallback: swipe.initialVelocity)
            let target = shown.strip?.settling(velocity: velocity, viewportWidth: shown.viewportLength, gap: policy.padding.windowGap, dynamics: policy.stripDynamics)
            interactionMode = .idle
            return moveStrip(in: swipe.workspace, to: target, focusing: true)
        case (.swipe, _, _), (.pinch, _, _), (.rotation, _, _): return gesture.deviceID == swipe.deviceID ? cancelStripSwipe() : []
        }
    }

    mutating func cancelStripSwipe() -> [DesktopEffect] {
        interactionMode[case: \.swiping].map { swipe in
            interactionMode = .idle
            return editLayout(in: swipe.workspace, recordingHistory: false) { workspace in workspace.strip = workspace.strip.scrolling(to: swipe.initialViewport) }
        } ?? []
    }

    mutating func centerStripColumn(_ columnID: UUID, in key: LogicalWorkspaceKey) -> [DesktopEffect] {
        projection(for: key).map { shown in
                let target = shown.strip.flatMap { strip in
                    strip.columns.firstIndex { column in column.id == columnID }.map { index in
                        strip.focusingColumn(index, viewportWidth: shown.viewportLength, gap: policy.padding.windowGap, alignment: .center)
                    }
                }
            return target.map { strip in moveStrip(in: key, to: strip, focusing: true) } ?? []
        } ?? []
    }

    private mutating func dragStrip(_ swipe: StripSwipeState, to gesture: TrackpadGestureEvent, over shown: WorkspaceProjection) -> [DesktopEffect] {
        let gap = policy.padding.windowGap
        let width = shown.viewportLength
        let normalized = shown.primaryAxis == .horizontal ? swipe.originCentroid.x - gesture.centroid.x : gesture.centroid.y - swipe.originCentroid.y
        let travel = normalized * width
        let tracker = swipe.tracker.recording(position: travel, at: gesture.timestamp / .seconds(1))
        let limit = shown.strip?.columnTracks(viewportWidth: width, gap: gap).last?.start ?? 0
        let current = layoutWorkspaces[swipe.workspace]?.strip.viewport
        let shift = (current?.viewOffset ?? 0) - (shown.strip?.viewport.viewOffset ?? 0)
        let offset = policy.stripDynamics.rubberBand(swipe.initialViewport.viewOffset - shift + travel, within: 0...max(0, limit)) + shift
        interactionMode = .swiping(
            StripSwipeState(
                deviceID: swipe.deviceID, workspace: swipe.workspace, initialViewport: swipe.initialViewport, originCentroid: swipe.originCentroid, tracker: tracker,
                initialVelocity: swipe.initialVelocity))
        return editLayout(in: swipe.workspace, recordingHistory: false) { workspace in
            workspace.strip = workspace.strip.scrolling(to: ViewportState(activeColumnIndex: workspace.strip.viewport.activeColumnIndex, viewOffset: offset))
        }
    }

    private mutating func moveStrip(in key: LogicalWorkspaceKey, to projected: StripWorkspace<WindowSnapshot.ID>?, focusing: Bool) -> [DesktopEffect] {
        let dynamics = policy.stripDynamics
        let gap = policy.padding.windowGap
        let width = projection(for: key)?.viewportLength ?? 0
        switch (layoutWorkspaces[key], projected, projected?.activeMember) {
        case let (workspace?, projected?, member?) where projected.columns.indices.contains(projected.viewport.activeColumnIndex):
            let column = projected.columns[projected.viewport.activeColumnIndex].id
            let stored = workspace.strip
            let targetIndex = stored.columns.firstIndex { candidate in candidate.id == column } ?? stored.viewport.activeColumnIndex
            let retainedStart = stored.columnTracks(viewportWidth: width, gap: gap).dropFirst(targetIndex).first?.start ?? 0
            let projectedStart = projected.columnTracks(viewportWidth: width, gap: gap).dropFirst(projected.viewport.activeColumnIndex).first?.start ?? 0
            let target = ViewportState(activeColumnIndex: targetIndex, viewOffset: projected.viewport.viewOffset + retainedStart - projectedStart)
            let velocity: Double =
                switch projected.viewport.transition {
                case .spring(_, let initialVelocity): initialVelocity
                case .jump, .deceleration, .edgeScroll, nil: 0
                }
            let duration = dynamics.springDuration(displacement: stored.viewport.viewOffset - target.viewOffset, velocity: velocity)
            let next = StripMotion(
                revision: workspace.motionRevision + 1, from: stored.viewport, to: target, initialVelocity: velocity, dynamics: dynamics, duration: duration, focusAtEnd: focusing ? member : nil)
            layoutWorkspaces[key]?.motionRevision = next.revision
            layoutWorkspaces[key]?.stripMotion = next
            return next.duration > 0 ? [.animateStrip(workspace: key, motion: next)] : advanceStripMotion(for: key, expected: next, elapsed: 0)
        case (_, _, _): return []
        }
    }

    mutating func advanceStripMotion(for key: LogicalWorkspaceKey, expected: StripMotion, elapsed: Double) -> [DesktopEffect] {
        switch (isWorkspaceVisible(key), layoutWorkspaces[key]?.stripMotion == expected, elapsed >= expected.duration) {
        case (true, true, false): return editLayout(in: key, recordingHistory: false) { workspace in workspace.strip = workspace.strip.scrolling(to: expected.viewport(at: elapsed)) }
        case (true, true, true):
            return editLayout(in: key, focusing: expected.focusAtEnd, recordingHistory: false) { workspace in
                workspace.strip = workspace.strip.scrolling(to: expected.to)
                workspace.stripMotion = nil
            }
        case (_, _, _): return []
        }
    }

    // --- [WINDOW_LIFECYCLE]

    mutating func observe(_ snapshot: WindowSnapshot) -> [DesktopEffect] {
        let previous = windows[snapshot.id]
        let home = windowMembership[snapshot.id]
        let protected = layoutParkedWindows.contains(snapshot.id)
        let window = snapshot.with { next in
            next.creationRank = previous?.creationRank ?? nextCreationRank
            switch (protected, home, previous) {
            case let (true, home?, prior?):
                next.spaceID = home.surface.spaceID
                next.displayID = display(uuid: home.surface.displayUUID)?.id ?? prior.displayID
                next.frame = prior.frame
                next.isHidden = prior.isHidden
            case (_, _, _): break
            }
        }
        windows[window.id] = window
        nextCreationRank = max(nextCreationRank, window.creationRank + 1)
        let moved = previous.map { prior in prior.spaceID != window.spaceID || prior.displayID != window.displayID } == true
        let destination = display(for: window).map { display in workspaceKey(on: ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID)) }
        let oldHome = home.flatMap { held in moved && destination?.surface != held.surface ? held : nil }
        windowMembership[window.id] = oldHome == nil ? home ?? destination : destination
        _ = oldHome.map { key in evict(window.id, from: key) }
        let ruled = applyRules(to: window, since: previous?.ruleTarget)
        let changed =
            previous.map { prior in prior.isHidden != window.isHidden || prior.isMinimized != window.isMinimized || prior.isFullscreen != window.isFullscreen || prior.tabGroupID != window.tabGroupID }
            ?? true
        let outlined = previous.map { prior in prior.frame != window.frame || prior.cornerRadii != window.cornerRadii || changed } == true ? focusBorder(affecting: [window.id]) : []
        let inserted = previous == nil ? [.syncWindowNotifications(windows.keys.sorted())] + (isProjectedVisible(window) ? placeNewWindow(window.id) : []) : []
        let layout = previous == nil || moved || changed || previous?.ruleTarget != window.ruleTarget ? admit(window.id) : []
        let departed = oldHome.map { key in reconcile(workspaceKey(on: key.surface)) } ?? []
        return ruled + inserted + departed + layout + outlined
    }

    mutating func observe(_ event: WindowServerEvent) -> [DesktopEffect] {
        switch event {
        case .windowDestroyed(let number): forget(.init(rawValue: number))
        case .windowHidden(let number): conceal(.init(rawValue: number))
        case .windowShown(let number): admit(.init(rawValue: number)) { window in window.isHidden = false } + focusBorder(affecting: [.init(rawValue: number)])
        case .windowAddedToSpace(let space, let number): admit(.init(rawValue: number)) { window in window.spaceID = .init(rawValue: space) } + restoreDeferredStash()
        case .windowRemovedFromSpace: []
        case .windowCreated(let number): [.syncWindowNotifications(windows.keys.sorted())] + admit(.init(rawValue: number))
        case .windowMoved(let number), .windowResized(let number), .windowTitleChanged(let number): focusBorder(affecting: [.init(rawValue: number)])
        case .windowReordered: []
        case .activeSpaceChanged: cancelStripSwipe() + restoreDeferredStash() + reconcileVisibleWorkspaces()
        case .frontmostApplicationChanged(let pid, _): revealStash(of: pid, bundleID: windows.values.first { window in window.pid == pid }?.bundleID)
        case .missionControlChanged(active: true): exitInteractionMode() + [.hideFocusBorder, .hideWorkspaceNavigation]
        case .missionControlChanged(active: false): [focusBorder] + reconcileVisibleWorkspaces()
        case .secureInputChanged(enabled: true): exitInteractionMode()
        case .secureInputChanged(enabled: false): []
        case .applicationUnresponsive(let pid, _): focusedWindowID.flatMap { id in windows[id]?.pid } == pid ? [.hideFocusBorder] : []
        case .applicationResponsive(let pid, _): focusedWindowID.flatMap { id in windows[id]?.pid } == pid ? [focusBorder] : []
        }
    }

    private mutating func admit(_ windowID: WindowSnapshot.ID, _ patch: (inout WindowSnapshot) -> Void = { _ in }) -> [DesktopEffect] {
        switch windows[windowID] {
        case let current? where !layoutParkedWindows.contains(windowID):
            let snapshot = current.with(patch)
            switch snapshot.spaceID == current.spaceID {
            case true: windows[windowID] = snapshot
            case false: return observe(snapshot)
            }
            return workspaceKey(for: snapshot).map { key in
                windowMembership[windowID] = key
                seed([snapshot], in: key)
                return reconcile(workspaceKey(on: key.surface))
            } ?? []
        case let window?: return workspaceKey(for: window).map { key in reconcile(workspaceKey(on: key.surface)) } ?? []
        case nil: return []
        }
    }

    private mutating func evict(_ windowID: WindowSnapshot.ID, from key: LogicalWorkspaceKey) {
        let remove = { (layout: LogicalWorkspace.Layout) -> LogicalWorkspace.Layout in
            LogicalWorkspace.Layout(mode: layout.mode, tiling: layout.tiling.removing(windowID), strip: layout.strip.removingWindow(windowID))
        }
        _ = layoutWorkspaces[key].map { workspace in
            layoutWorkspaces[key]?.layout = remove(workspace.layout)
            layoutWorkspaces[key]?.undo = workspace.undo.map(remove)
            layoutWorkspaces[key]?.redo = workspace.redo.map(remove)
        }
        _ = layoutWorkspaces[key]?.focused == windowID ? (layoutWorkspaces[key]?.focused = nil) : ()
    }

    private mutating func conceal(_ windowID: WindowSnapshot.ID) -> [DesktopEffect] {
        switch layoutParkedWindows.contains(windowID) {
        case true: return []
        case false:
            windows[windowID]?.isHidden = true
            let key = windowMembership[windowID]
            let fallback = focusedWindowID == windowID ? frontmostWindow?.id : nil
            return (focusedWindowID == windowID ? observeFocus(fallback) : []) + (key.map { key in reconcile(key) } ?? [])
        }
    }

    private mutating func forget(_ windowID: WindowSnapshot.ID) -> [DesktopEffect] {
        let released = forgetStash([windowID])
        let concealed = conceal(windowID)
        let removed = windows.removeValue(forKey: windowID)
        ledger = ledger.removing(windowID)
        zoneTabs = zoneTabs.compactMapValues { group in group.retaining { id in id != windowID } }
        let home = windowMembership.removeValue(forKey: windowID)
        layoutParkedWindows.remove(windowID)
        scratchpads = scratchpads.filter { _, id in id != windowID }
        let layout =
            home.map { key in
                evict(windowID, from: key)
                return reconcile(workspaceKey(on: key.surface))
            } ?? []
        return released + concealed + (removed == nil ? [] : [.syncWindowNotifications(windows.keys.sorted())]) + layout
    }

    mutating func observeFocus(_ candidate: WindowSnapshot.ID?) -> [DesktopEffect] {
        let selected = candidate.flatMap { id in
            windows[id].flatMap { window in window.isVisible && !layoutParkedWindows.contains(id) && (window.isSticky || workspaceKey(for: window).map(isWorkspaceVisible) != false) ? window.id : nil }
        }
        let previous = exchange(&focusedWindowID, with: selected)
        switch selected {
        case let id? where previous != selected:
            nextMRURank += 1
            windows[id]?.mruRank = -nextMRURank
        default: break
        }
        let layout =
            selected.flatMap { id in
                windows[id].flatMap { window in workspaceKey(for: window) }.map { key in
                    let changed = layoutWorkspaces[key]?.stripMotion == nil && rememberLayoutFocus(id, in: key)
                    return changed ? reconcile(key) : []
                }
            } ?? []
        return (previous == selected ? [] : (previous.map { id in revealStash([(id, .hidden)]) } ?? []) + [focusBorder]) + layout
    }

    @discardableResult private mutating func rememberLayoutFocus(_ id: WindowSnapshot.ID, in key: LogicalWorkspaceKey) -> Bool {
        let current = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
        var next = current
        next.focused = id
        next.tiling = current.tiling.focusingMember(id)
        let strip = current.strip.focusing(id)
        let shown = projection(for: key)
        let width = shown?.viewportLength ?? 0
        let oriented = strip.oriented(on: shown?.primaryAxis ?? strip.axis, viewportLength: width, gap: policy.padding.windowGap)
        next.strip = oriented == current.strip ? oriented : oriented.focusingColumn(oriented.viewport.activeColumnIndex, viewportWidth: width, gap: policy.padding.windowGap)
        layoutWorkspaces[key] = next
        return next != current
    }

    private mutating func applyRules(to window: WindowSnapshot, since previous: RuleTarget?) -> [DesktopEffect] {
        let matched = (previous == window.ruleTarget ? [] : rules.matching(window.ruleTarget, since: previous)).filter { rule in !(rule.outcome.isOneShot && consumedOneShotRuleIDs.contains(rule.id)) }
        consumedOneShotRuleIDs.formUnion(matched.filter(\.outcome.isOneShot).map(\.id))
        return matched.map(\.outcome).flatMap { (outcome: WindowRuleOutcome) -> [DesktopEffect] in
            let opacity = outcome.opacity.map { value in Float(min(max(0.05, value), 1)) }
            windows[window.id] = windows[window.id]?.with { next in
                next.opacity = opacity ?? next.opacity
                next.isSticky = outcome.stickyAcrossSpaces ?? next.isSticky
            }
            _ = outcome.scratchpadName.flatMap { name in name.isEmpty ? nil : name }.map { name in scratchpads[name] = window.id }
            _ = windowMembership[window.id].map { key in
                let target = outcome.spaceIndex.map { index in LogicalWorkspaceKey(surface: key.surface, slot: .init(rawValue: max(1, index))) } ?? key
                windowMembership[window.id] = target
                _ = key != target ? evict(window.id, from: key) : ()
                var workspace = layoutWorkspaces[target] ?? LogicalWorkspace(policy: policy)
                workspace.tiling =
                    outcome.manageFloating.map { floating in workspace.tiling.floating.contains(window.id) == floating ? workspace.tiling : workspace.tiling.togglingFloating(window.id) }
                    ?? workspace.tiling
                layoutWorkspaces[target] = workspace
                seed(windows[window.id].map { window in [window] } ?? [], in: target)
            }
            let scratchPark =
                outcome.scratchpadName.flatMap { name in scratchpads[name] == window.id ? windowMembership[window.id] : nil }.map { key -> [DesktopEffect] in
                    switch (isWorkspaceVisible(key), windows[window.id]?.isHidden) {
                    case (false, false?):
                        windows[window.id]?.isHidden = true
                        return [parking(window)]
                    case (_, _): return []
                    }
                } ?? []
            let commands: [WindowCommand] = [outcome.displayIndex.map { index in .display(selector: .index(slot: index)) }, outcome.zoneIndex.map { index in .zone(index: index) }, outcome.command]
                .compactMap(\.self)
            return (opacity.map { alpha in [DesktopEffect.setWindowAlpha(windowID: window.id, alpha: alpha)] } ?? []) + scratchPark
                + commands.flatMap { command in execute(command, on: .window(id: window.id)) }
        }
    }
}
