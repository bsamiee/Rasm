internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import OrderedCollections
internal import SwiftUI
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct TileDropPlan: Equatable, Sendable {
    let workspace: LogicalWorkspaceKey
    let windowID: WindowSnapshot.ID
    let targetID: WindowSnapshot.ID
    let targetCreationRank: Int
    let zone: DropZone
    let display: DisplayFrame
    let targetFrame: CGRect
    let previewFrame: CGRect
    let previous: LogicalWorkspace.Layout
    let next: LogicalWorkspace.Layout
    let nextStripColumn: UInt64
}

private struct WindowObservation {
    let window: WindowSnapshot
    let previous: WindowSnapshot?
    let reportedMembership: Bool
    let retiredSurface: ZoneSurfaceKey?
    let retirement: [DesktopEffect]
}

struct SplitResizePlan: Equatable, Sendable {
    // --- [INPUT]

    enum Position: Equatable, Sendable {
        case pointer(CGPoint)
        case native(CGRect)
    }

    // --- [LAYOUT]

    let workspace: LogicalWorkspaceKey
    let windowID: WindowSnapshot.ID
    let original: TilingWorkspace<WindowSnapshot.ID>
    let dividers: [TilingNode<WindowSnapshot.ID>.Divider]
    let origin: Position
    let projectedAnchor: CGRect

    var nativeAnchor: WindowSnapshot.ID? {
        switch origin {
        case .pointer: nil
        case .native: windowID
        }
    }

    func resizing(_ tiling: TilingWorkspace<WindowSnapshot.ID>, to position: Position) -> TilingWorkspace<WindowSnapshot.ID> {
        dividers.reduce(tiling) { current, divider in
            switch (origin, position) {
            case (.pointer(let start), .pointer(let end)): current.resizing(divider, to: end, from: start)
            case (.native(let start), .native(let end)) where start.isFiniteNonEmpty && end.isFiniteNonEmpty:
                divider.edge(for: windowID).map { edge in
                    let axis = divider.axis.lanes
                    let before = start.divided(atDistance: 0, from: edge.rectEdge).slice
                    let after = end.divided(atDistance: 0, from: edge.rectEdge).slice
                    let moved = start.size[keyPath: axis.length] != end.size[keyPath: axis.length] && before[keyPath: axis.center] != after[keyPath: axis.center]
                    let projected = projectedAnchor.divided(atDistance: 0, from: edge.rectEdge).slice
                    return moved ? current.resizing(divider, to: after.origin, from: projected.origin) : current.restoring(divider, from: original)
                } ?? current
            case (.native, .native), (.pointer, .native), (.native, .pointer): current
            }
        }
    }

    func restoring(_ tiling: TilingWorkspace<WindowSnapshot.ID>) -> TilingWorkspace<WindowSnapshot.ID> { dividers.reduce(tiling) { current, divider in current.restoring(divider, from: original) } }
}

struct StripMotion: Equatable, Sendable {
    let revision: UInt64
    let from: ViewportState
    let to: ViewportState
    let initialVelocity: Double
    let dynamics: StripDynamicsPolicy
    let duration: Double
    let targetColumn: UUID
    let geometry: StripWorkspace<WindowSnapshot.ID>.Geometry
    let focusAtEnd: WindowSnapshot.ID?

    func viewport(at elapsed: Double) -> ViewportState {
        let sample = dynamics.spring(displacement: from.viewOffset - to.viewOffset, velocity: initialVelocity, at: elapsed)
        return ViewportState(activeColumnIndex: from.activeColumnIndex, viewOffset: to.viewOffset + sample.displacement)
    }
}

struct StripSwipeState: Equatable, Sendable {
    let workspace: LogicalWorkspaceKey
    let initialViewport: ViewportState
    let originCentroid: CGPoint
    let geometry: StripWorkspace<WindowSnapshot.ID>.Geometry
    let tracker: SwipeVelocityTracker
    let initialVelocity: Double
}

extension DesktopState {
    // --- [COMMANDS]

    mutating func tile(_ command: WindowCommand, on target: WindowTarget) -> [DesktopEffect] {
        let window = resolveWindow(for: target).flatMap { window in isProjectedVisible(window) && !window.isFullscreen ? window : nil }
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
            case (.tileFocus(let direction), let id?, _): return layoutNeighbor(of: id, direction: direction, in: shown).map { neighbor in selectLayoutMember(neighbor) } ?? []
            case (.tileMove(let direction), let id?, .strip):
                return shown.strip?.adjacent(to: id, direction: direction).map { neighbor in editStrip(in: key, over: shown) { strip in strip.moving(id, past: neighbor, direction: direction) } } ?? []
            case (.tileSwap(let direction), let id?, .strip):
                return shown.strip?.adjacent(to: id, direction: direction).map { neighbor in editStrip(in: key, over: shown) { strip in strip.swapping(id, with: neighbor) } } ?? []
            case (.tileMove(let direction), let id?, _), (.tileSwap(let direction), let id?, _):
                let drop: DropZone = command == .tileMove(direction: direction) ? .split(edge: direction) : .centerSwap
                return shown.tree?.neighbor(of: id, direction: direction, includingTabs: false).map { neighbor in
                    editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.applyingDrop(drop, dragged: id, onto: neighbor) }
                } ?? []
            case (.tilePromote, let id?, .strip): return shown.frames[id] == nil ? [] : editStrip(in: key, over: shown) { strip in strip.focusing(id).movingActiveColumn(by: -strip.columns.count) }
            case (.tilePromote, let id?, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.promoting(id) }
            case (.tileToggleFloat, let id?, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.togglingFloating(id) }
            case (.tileBalance, _, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.balancing() }
            case (.tileFlatten, _, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.flattening() }
            case (.tileLayout(let style), let member, _): return editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.settingContainerStyle(style, containing: member) }
            case (.stripMove(let offset), _, .strip):
                return shown.strip.flatMap { strip in
                    strip.columns.indices.last.map { limit in
                        let index = min(max(0, strip.viewport.activeColumnIndex + min(max(-limit, offset), limit)), limit)
                        return strip.columns[index].id
                    }
                }.map { destination in
                    editStrip(in: key, over: shown) { strip in
                        strip.columns.firstIndex { column in column.id == destination }.map { index in strip.movingActiveColumn(by: index - strip.viewport.activeColumnIndex) } ?? strip
                    }
                } ?? []
            case (.stripResize(let size), _, .strip): return editStrip(in: key, over: shown) { strip in strip.resizingActiveColumn(to: size) }
            case (.stripCenter, _, .strip): return moveStrip(in: key, over: shown, to: shown.strip?.centeringActiveColumn(viewportWidth: shown.viewportLength, gap: gap), focusing: false)
            case (.stripToggleTabbed, _, .strip): return editStrip(in: key, over: shown) { strip in strip.togglingActiveColumnTabbed() }
            case (.stripConsume(let direction), _, .strip):
                return shown.strip.flatMap { strip in direction.axis == strip.axis ? strip.activeMember.flatMap { member in strip.adjacent(to: member, direction: direction) } : nil }.map { neighbor in
                    editStrip(in: key, over: shown) { strip in strip.consuming(neighbor) }
                } ?? []
            case (.stripExpel, _, .strip):
                return shown.strip?.activeMember.flatMap { member in layoutWorkspaces[key].map { workspace in (member, workspace) } }.map { member, current in
                    var next = current
                    let columnID = next.allocateColumnID()
                    let selected = current.strip.oriented(on: shown.primaryAxis, viewportLength: shown.viewportLength, gap: gap).focusing(member)
                    next.strip = selected.expellingActiveMember(columnID: columnID)
                    return next.strip == selected ? [] : editLayout(in: key, focusing: member) { workspace in workspace = next }
                } ?? []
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
        return tiled
            ?? (shown.frames[id] ?? shown.floatingFrames[id]).flatMap { source in
                let step = direction.step
                let candidates = orderedWindows.lazy.compactMap { window -> (id: WindowSnapshot.ID, distance: CGFloat)? in
                    (shown.frames[window.id] ?? shown.floatingFrames[window.id]).flatMap { frame in
                        let (x, y) = (frame.midX - source.midX, frame.midY - source.midY)
                        return x * CGFloat(step.dx) + y * CGFloat(step.dy) > DesktopPolicy.Defaults.standard.directionalProjectionThreshold ? (window.id, hypot(x, y)) : nil
                    }
                }
                return candidates.min { lhs, rhs in lhs.distance < rhs.distance }?.id
            }
    }

    mutating func selectLayoutMember(_ id: WindowSnapshot.ID) -> [DesktopEffect] {
        switch (windows[id], windows[id].flatMap { window in workspaceKey(for: window) }) {
        case (let window?, let key?) where window.isVisible && isWorkspaceVisible(key):
            let shown = projection(for: key)
            switch (shown?.frames[id], shown?.floatingFrames[id], shown?.backgroundTabs[id], shown?.offscreen.contains(id)) {
            case (_?, _, _, _), (_, _?, _, _), (_, _, _?, _), (_, _, _, true?): return editLayout(in: key, focusing: id, recordingHistory: false) { workspace in workspace.stripMotion = nil }
            case (_, _, _, _): return []
            }
        case (_, _): return []
        }
    }

    // --- [DRAG_PLANS]

    func tileDrop(_ target: DragDropTarget, dragging windowID: WindowSnapshot.ID) -> TileDropPlan? {
        switch (windows[windowID], windows[target.id]) {
        case (let source?, let destination?)
        where source.id != destination.id && !source.isFullscreen && stash.entries[source.id] == nil && !layoutParkedWindows.contains(source.id) && destination.pid == target.ownerPID
            && destination.nativeMembershipConfirmed && !layoutParkedWindows.contains(destination.id):
            return workspaceKey(for: source).flatMap { key in
                let shown = isWorkspaceVisible(key) ? projection(for: key) : nil
                return switch (layoutWorkspaces[key], shown) {
                case (let workspace?, let shown?) where isProjectedVisible(source, in: key, using: shown) && shown.frames[destination.id] != nil:
                    tileDrop(target.zone, dragging: source.id, onto: destination, on: shown, in: key, from: workspace)
                default: nil
                }
            }
        default: return nil
        }
    }

    private func tileDrop(
        _ zone: DropZone, dragging windowID: WindowSnapshot.ID, onto target: WindowSnapshot, on shown: WorkspaceProjection, in key: LogicalWorkspaceKey, from workspace: LogicalWorkspace
    ) -> TileDropPlan? {
        let targetID = target.id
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
            let floated = workspace.tiling.isFloating(windowID)
            let edited = zone == .centerSwap && floated ? original : original.dropping(zone, dragging: windowID, onto: targetID, newColumnID: columnID, stackLimit: policy.maximumTileStack)
            next.tiling = floated ? workspace.tiling.togglingFloating(windowID) : workspace.tiling
            next.strip = edited.focusingColumn(edited.viewport.activeColumnIndex, viewportWidth: shown.viewportLength, gap: gap)
            let eligible = Set(strip.columns.flatMap(\.members)).union([windowID])
            destination =
                edited == original ? nil : next.strip.retaining(eligible.contains, viewportWidth: shown.viewportLength, gap: gap).resolveLayout(in: shown.bounds, gap: gap, columnGap: gap)[windowID]
        case (_, _): return nil
        }
        return destination.flatMap { frame in
            shown.frames[targetID].map { targetFrame in
                TileDropPlan(
                    workspace: key, windowID: windowID, targetID: targetID, targetCreationRank: target.creationRank, zone: zone, display: shown.display, targetFrame: targetFrame, previewFrame: frame,
                    previous: workspace.layout, next: next.layout, nextStripColumn: next.nextStripColumn)
            }
        }
    }

    mutating func drop(_ plan: TileDropPlan) -> [DesktopEffect] {
        let shown = projection(for: plan.workspace)
        let source = windows[plan.windowID].flatMap { window in isProjectedVisible(window) && !window.isFullscreen && stash.entries[window.id] == nil ? workspaceKey(for: window) : nil }
        let current = layoutWorkspaces[plan.workspace]
        return windows[plan.targetID]?.creationRank == plan.targetCreationRank && shown?.display == plan.display && shown?.frames[plan.targetID] == plan.targetFrame && source == plan.workspace
            && current?.layout == plan.previous && isWorkspaceVisible(plan.workspace)
            ? editLayout(in: plan.workspace, focusing: plan.windowID) { workspace in
                workspace.layout = plan.next
                workspace.nextStripColumn = plan.nextStripColumn
                workspace.stripMotion = nil
            } : []
    }

    func splitResize(at cursor: CGPoint, for windowID: WindowSnapshot.ID, touching edges: Set<DisplayDirection>, from origin: SplitResizePlan.Position) -> SplitResizePlan? {
        windows[windowID].flatMap { window in
            workspaceKey(for: window).flatMap { key in isWorkspaceVisible(key) ? key : nil }.flatMap { key in
                let gap = policy.padding.windowGap
                let minimum = policy.minimumWindowSize
                let projected = projection(for: key)
                switch (layoutWorkspaces[key], projected, projected?.frames[windowID]) {
                case (let workspace?, let shown?, let frame?):
                    let dividers = DisplayDirection.allCases.filter { edge in edges.isEmpty || edges.contains(edge) }.compactMap { edge in
                        shown.tree?.divider(at: cursor, in: shown.bounds, gap: gap, minimumSize: minimum, for: windowID, touching: edge)
                    }
                    return dividers.isEmpty ? nil : SplitResizePlan(workspace: key, windowID: windowID, original: workspace.tiling, dividers: dividers, origin: origin, projectedAnchor: frame)
                case (_, _, _): return nil
                }
            }
        }
    }

    mutating func resizeSplit(_ plan: SplitResizePlan, to position: SplitResizePlan.Position) -> [DesktopEffect] {
        let current = windows[plan.windowID].flatMap { window in workspaceKey(for: window) == plan.workspace && !window.isFullscreen ? window : nil }
        let mode = layoutWorkspaces[plan.workspace]?.mode ?? policy.defaultLayoutMode
        switch (current, mode) {
        case (let window?, .bsp), (let window?, .dwindle), (let window?, .containers):
            return window.isVisible && isWorkspaceVisible(plan.workspace) && stash.entries[window.id] == nil && layoutWorkspaces[plan.workspace]?.tiling.isFloating(window.id) != true
                ? editLayout(in: plan.workspace, includingDragged: plan.nativeAnchor == nil, retainingFrameOf: plan.nativeAnchor, recordingHistory: false) { workspace in
                    workspace.tiling = plan.resizing(workspace.tiling, to: position)
                } : []
        case (_, _): return []
        }
    }

    mutating func cancelSplitResize(_ plan: SplitResizePlan) -> [DesktopEffect] {
        editLayout(in: plan.workspace, includingDragged: plan.nativeAnchor == nil, retainingFrameOf: plan.nativeAnchor, recordingHistory: false) { workspace in
            workspace.tiling = plan.restoring(workspace.tiling)
        }
    }

    mutating func finishSplitResize(_ plan: SplitResizePlan, at position: SplitResizePlan.Position) -> [DesktopEffect] {
        let effects = resizeSplit(plan, to: position)
        let depth = ledger.undoDepth
        layoutWorkspaces[plan.workspace] = layoutWorkspaces[plan.workspace].map { current in
            let before = plan.restoring(current.tiling)
            return current.recording(before: .init(mode: current.mode, tiling: before, strip: current.strip), depth: depth)
        }
        return effects
    }

    // --- [LAYOUT]

    mutating func setLayoutMode(_ mode: LayoutMode, for key: LogicalWorkspaceKey) -> [DesktopEffect] {
        switch layoutWorkspaces[key] {
        case _ where key.slot < 1 || key.surface.spaceID == 0 || display(uuid: key.surface.displayUUID)?.isUsable != true: return []
        case let current? where current.mode == mode: return []
        case let existing:
            let members = workspaceMembers(key)
            let focused = focusedWindowID.flatMap { id in members.contains { window in window.id == id } ? id : nil }
            var workspace = existing ?? LogicalWorkspace(policy: policy)
            let before = workspace.layout
            workspace.mode = mode
            workspace.stripMotion = nil
            layoutWorkspaces[key] = workspace.recording(before: before, depth: ledger.undoDepth)
            seed(members, in: key)
            let current = layoutWorkspaces[key] ?? workspace
            let preferred = focused ?? current.focused ?? (mode == .strip ? projection(for: key)?.strip?.activeMember : nil)
            layoutWorkspaces[key] = preferred.map { id in rememberingLayoutFocus(id, in: current, on: key) } ?? current
            let visible = workspaceKey(on: key.surface)
            return switch visible {
            case key: reconcile(key) + (focused.flatMap { id in windows[id] }.map { isProjectedVisible($0) } == false ? observeFocus(nil) : [])
            case _ where isWorkspaceVisible(visible): [.refreshWorkspaceNavigation(visible)]
            default: []
            }
        }
    }

    mutating func rewindWorkspaceLayout(_ direction: LayoutHistoryDirection) -> [DesktopEffect] {
        workspaceKey(for: activeSpaceID).flatMap { key in
            layoutWorkspaces[key]?.stepping(direction).map { next in
                layoutWorkspaces[key] = next
                seed(workspaceMembers(key), in: key)
                return reconcile(key, focusing: next.focused)
            }
        } ?? []
    }

    mutating func reconcile(_ spaceID: Tagged<Space, UInt64>?) -> [DesktopEffect] { workspaceKey(for: spaceID).map { key in reconcile(key) } ?? [] }

    mutating func reconcileVisibleWorkspaces(excluding surface: ZoneSurfaceKey? = nil) -> [DesktopEffect] {
        displays.filter { display in activeSpaceByDisplay[display.uuid] != nil }.map(surfaceKey(for:)).filter { key in key != surface }.flatMap { key in reconcile(workspaceKey(on: key)) }
    }

    mutating func reconcile(
        _ key: LogicalWorkspaceKey, focusing member: WindowSnapshot.ID? = nil, explicitly: Bool = false, includingDragged: Bool = false, retainingFramesOf restoring: Set<WindowSnapshot.ID> = [],
        using projected: WorkspaceProjection? = nil, afterParking plannedParking: Set<WindowSnapshot.ID> = [], relocating moved: Set<WindowSnapshot.ID> = []
    ) -> [DesktopEffect] {
        switch projected ?? projection(for: key) {
        case let shown? where isWorkspaceVisible(key):
            let scratch = Set(scratchpads.values)
            let background = windows.values.filter { window in
                let home = workspaceKey(for: window)
                return home?.surface == key.surface && home != key && !window.isSticky && !scratch.contains(window.id) && window.isVisible && !window.isFullscreen
            }.map(\.id)
            let shouldPark = shown.temporarilyParked.union(background)
            let parkedHere = layoutParkedWindows.union(plannedParking).filter { id in windowMembership[id]?.surface == key.surface && !scratch.contains(id) }
            let revealing = parkedHere.subtracting(shouldPark)
            let unparked: [DesktopEffect] = revealing.sorted().map { id in .unparkWindow(windowID: id, targetSpaceID: key.surface.spaceID) }
            let parked = shouldPark.subtracting(parkedHere).sorted().compactMap { id in windows[id] }.map(parking)
            let dragging = includingDragged ? nil : interactionMode[case: \.dragging]?.windowID
            let transferred = revealing.union(moved)
            let frames = shown.frames.merging(shown.floatingFrames.filter { id, _ in transferred.contains(id) }) { tiled, _ in tiled }
            let writes = commitFrames(frames.filter { id, _ in id != dragging && !restoring.contains(id) }, on: shown.display, history: .skip, reasserting: transferred)
            let selection = member.flatMap { id in explicitly || shown.frames[id] != nil || shown.floatingFrames[id] != nil ? id : nil }
            let focused = explicitly || selection != focusedWindowID ? focus(selection) : []
            return unparked + writes + focused + parked + [.refreshWorkspaceNavigation(key)]
        case .some, nil: return []
        }
    }

    private mutating func editLayout(
        in key: LogicalWorkspaceKey, focusing member: WindowSnapshot.ID? = nil, includingDragged: Bool = false, retainingFrameOf retained: WindowSnapshot.ID? = nil, recordingHistory: Bool = true,
        _ edit: (inout LogicalWorkspace) -> Void
    ) -> [DesktopEffect] {
        let previous = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
        var next = previous
        edit(&next)
        let invalidatedMotion = next.strip.columns != previous.strip.columns || next.tiling.floating != previous.tiling.floating
        next.stripMotion = invalidatedMotion ? nil : next.stripMotion
        let focused = member.map { id in rememberingLayoutFocus(id, in: next, on: key) } ?? next
        let changed = focused != previous
        layoutWorkspaces[key] = changed ? (recordingHistory ? focused.recording(before: previous.layout, depth: ledger.undoDepth) : focused) : layoutWorkspaces[key]
        let retainedFrames = Set([retained].compactMap(\.self))
        return changed || member.map({ id in focusedWindowID != id }) == true ? reconcile(key, focusing: member, includingDragged: includingDragged, retainingFramesOf: retainedFrames) : []
    }

    private mutating func editStrip(in key: LogicalWorkspaceKey, over shown: WorkspaceProjection, _ edit: (StripWorkspace<WindowSnapshot.ID>) -> StripWorkspace<WindowSnapshot.ID>) -> [DesktopEffect] {
        let width = shown.viewportLength
        let gap = policy.padding.windowGap
        return shown.strip?.activeMember.flatMap { member in layoutWorkspaces[key].map { workspace in (member, workspace) } }.map { member, previous in
            let strip = previous.strip.oriented(on: shown.primaryAxis, viewportLength: width, gap: gap).focusing(member)
            let edited = edit(strip)
            return edited == strip
                ? []
                : editLayout(in: key, focusing: edited.activeMember) { workspace in
                    workspace.stripMotion = nil
                    workspace.strip = edited
                }
        } ?? []
    }

    mutating func seed(_ arrivals: [WindowSnapshot], in key: LogicalWorkspaceKey) {
        var workspace = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
        let mode = workspace.mode ?? policy.defaultLayoutMode
        let gap = policy.padding.windowGap
        arrivals.filter { window in windowMembership[window.id] == nil }.forEach { window in windowMembership[window.id] = key }
        let scratch = Set(scratchpads.values)
        let candidates = arrivals.filter { window in
            windowMembership[window.id] == key && window.nativeMembershipConfirmed && window.isVisible && !window.isFullscreen && !window.isSticky && !scratch.contains(window.id)
        }
        switch mode {
        case .float: ()
        case .bsp, .dwindle, .containers:
            let known = Set(workspace.tiling.root?.windowIDs ?? [])
            let arriving = candidates.filter { window in !known.contains(window.id) }
            let shown = arriving.isEmpty ? nil : projection(for: key)
            let focused = workspace.focused.flatMap { id in shown?.tree?.contains(id) == true ? id : nil }
            workspace.tiling =
                arriving.reduce((workspace.tiling, shown?.tree?.windowIDs.last)) { state, window in
                    let anchor = focused ?? state.1
                    let frame = anchor.flatMap { id in shown?.frames[id] ?? windows[id]?.frame } ?? shown?.bounds ?? window.frame
                    let axis = LayoutAxis(splitting: mode == .dwindle ? window.frame : frame)
                    let next = state.0.inserting(window.id, beside: anchor, axis: axis)
                    let tiling: TilingWorkspace<WindowSnapshot.ID> =
                        switch (mode, next.root) {
                        case (.containers, .split), (.containers, .leaf): next.settingContainerStyle(.tiles)
                        case (_, _): next
                        }
                    return (tiling, tiling.isFloating(window.id) ? anchor : window.id)
                }.0
        case .strip:
            let existing = Set(workspace.strip.columns.flatMap(\.members))
            let fresh = candidates.filter { window in !existing.contains(window.id) }
            let bounds = display(uuid: key.surface.displayUUID)?.paddedBounds(using: policy.padding)
            let axis = bounds.map { frame in LayoutAxis(splitting: frame) } ?? workspace.strip.axis
            let width = bounds.map { bounds in Double(bounds.size[keyPath: axis.lanes.length]) } ?? 0
            let original = workspace.strip
            workspace.strip = original.oriented(on: axis, viewportLength: width, gap: gap)
            fresh.forEach { window in
                let columnID = workspace.allocateColumnID()
                workspace.strip = workspace.strip.insertingColumn(StripColumn(members: [window.id], id: columnID))
            }
            workspace.strip = fresh.isEmpty || bounds == nil ? workspace.strip : workspace.strip.focusingColumn(workspace.strip.viewport.activeColumnIndex, viewportWidth: width, gap: gap)
            workspace.stripMotion = original == workspace.strip ? workspace.stripMotion : nil
        }
        layoutWorkspaces[key] = workspace
    }

    // --- [STRIP_CAMERA]

    mutating func beginStripSwipe(_ gesture: TrackpadGestureEvent, sign: Double) -> [DesktopEffect] {
        let key = workspaceKey(for: activeSpaceID).flatMap { key in isWorkspaceVisible(key) ? key : nil }
        let shown = key.flatMap { key in projection(for: key) }
        switch (gesture.kind, key, shown, shown?.stripGeometry, key.flatMap { key in layoutWorkspaces[key] }) {
        case (.swipe(let direction, _), let key?, let shown?, let geometry?, let current?) where shown.strip?.activeMember != nil && direction.axis == shown.primaryAxis:
            let camera = current.strip.oriented(on: shown.primaryAxis, viewportLength: shown.viewportLength, gap: policy.padding.windowGap)
            layoutWorkspaces[key]?.strip = camera
            layoutWorkspaces[key]?.stripMotion = nil
            interactionMode = .swiping(
                StripSwipeState(
                    workspace: key, initialViewport: camera.viewport, originCentroid: gesture.centroid, geometry: geometry,
                    tracker: SwipeVelocityTracker(policy: policy.stripDynamics).recording(position: 0, at: gesture.timestamp / .seconds(1)),
                    initialVelocity: sign * gesture.velocity * shown.viewportLength))
        case (_, _, _, _, _): ()
        }
        return []
    }

    mutating func steerStrip(_ swipe: StripSwipeState, with gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        let projected = isWorkspaceVisible(swipe.workspace) ? projection(for: swipe.workspace) : nil
        switch (gesture.kind, projected, projected?.strip, projected?.stripGeometry, layoutWorkspaces[swipe.workspace]?.strip.viewport) {
        case (.swipe(let direction, _), let shown?, let strip?, let geometry?, let retained?) where direction.axis == strip.axis && strip.activeMember != nil:
            let gap = policy.padding.windowGap
            let width = shown.viewportLength
            let dynamics = policy.stripDynamics
            let normalized = strip.axis == .horizontal ? swipe.originCentroid.x - gesture.centroid.x : gesture.centroid.y - swipe.originCentroid.y
            let travel = normalized * width
            let time = gesture.timestamp / .seconds(1)
            let shift = retained.viewOffset - strip.viewport.viewOffset
            let limit = strip.columnTracks(viewportWidth: width, gap: gap).last?.start ?? 0
            let offset = dynamics.rubberBand(swipe.initialViewport.viewOffset - shift + travel, within: 0...limit)
            switch gesture.phase {
            case .changed:
                interactionMode = .swiping(
                    StripSwipeState(
                        workspace: swipe.workspace, initialViewport: swipe.initialViewport, originCentroid: swipe.originCentroid, geometry: geometry,
                        tracker: swipe.tracker.recording(position: travel, at: time), initialVelocity: swipe.initialVelocity))
                return editLayout(in: swipe.workspace, recordingHistory: false) { workspace in
                    workspace.strip = workspace.strip.scrolling(to: ViewportState(activeColumnIndex: retained.activeColumnIndex, viewOffset: offset + shift))
                }
            case .ended:
                let tracker = swipe.tracker.samples.last?.position == travel ? swipe.tracker : swipe.tracker.recording(position: travel, at: time)
                let velocity = tracker.velocity(releasedAt: time, fallback: swipe.initialVelocity)
                let camera = strip.scrolling(to: ViewportState(activeColumnIndex: strip.viewport.activeColumnIndex, viewOffset: offset))
                let target = camera.settling(velocity: velocity, viewportWidth: width, gap: gap, dynamics: dynamics)
                interactionMode = .idle
                return moveStrip(in: swipe.workspace, over: shown, to: target, focusing: true)
            case .began: return []
            case .cancelled: return cancelStripSwipe()
            }
        case (_, _, _, _, _): return cancelStripSwipe()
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
            return moveStrip(in: key, over: shown, to: target, focusing: true)
        } ?? []
    }

    private mutating func moveStrip(in key: LogicalWorkspaceKey, over shown: WorkspaceProjection, to projected: StripWorkspace<WindowSnapshot.ID>?, focusing: Bool) -> [DesktopEffect] {
        let dynamics = policy.stripDynamics
        let gap = policy.padding.windowGap
        let width = shown.viewportLength
        let columnID = projected.flatMap { strip in strip.columns.dropFirst(strip.viewport.activeColumnIndex).first?.id }
        switch (layoutWorkspaces[key], projected, columnID, shown.stripGeometry) {
        case (let workspace?, let projected?, let columnID?, let geometry?):
            let stored = workspace.strip.oriented(on: shown.primaryAxis, viewportLength: width, gap: gap)
            let target = projected.retainedViewport(in: stored, width: width, gap: gap)
            let velocity: Double =
                switch projected.viewport.transition {
                case .spring(_, let initialVelocity): initialVelocity
                case .jump, .deceleration, .edgeScroll, nil: 0
                }
            return target.map { target in
                let duration = dynamics.springDuration(displacement: stored.viewport.viewOffset - target.viewOffset, velocity: velocity)
                let next = StripMotion(
                    revision: workspace.motionRevision + 1, from: stored.viewport, to: target, initialVelocity: velocity, dynamics: dynamics, duration: duration, targetColumn: columnID,
                    geometry: geometry, focusAtEnd: focusing ? projected.activeMember : nil)
                layoutWorkspaces[key]?.strip = stored
                layoutWorkspaces[key]?.motionRevision = next.revision
                layoutWorkspaces[key]?.stripMotion = next
                return next.duration > 0 ? [.animateStrip(workspace: key, motion: next)] : advanceStripMotion(for: key, expected: next, elapsed: 0)
            } ?? []
        case (_, _, _, _): return []
        }
    }

    mutating func advanceStripMotion(for key: LogicalWorkspaceKey, expected: StripMotion, elapsed: Double) -> [DesktopEffect] {
        let workspace = elapsed >= 0 && isWorkspaceVisible(key) ? layoutWorkspaces[key] : nil
        return workspace.flatMap { current in current.stripMotion?.revision == expected.revision ? current : nil }.map { current in
            let ongoing = elapsed < expected.duration
            let viewport = ongoing ? expected.viewport(at: elapsed) : expected.to
            var moved = current
            moved.strip = current.strip.scrolling(to: viewport)
            let shown = projection(for: key, using: moved)
            let valid = shown?.stripGeometry == expected.geometry && shown?.strip?.columns.contains { column in column.id == expected.targetColumn } == true
            switch (valid, ongoing) {
            case (true, true):
                layoutWorkspaces[key] = moved
                return moved.strip.viewport == current.strip.viewport ? [] : reconcile(key, using: shown)
            case (true, false):
                return editLayout(in: key, focusing: expected.focusAtEnd, recordingHistory: false) { workspace in
                    workspace.strip = moved.strip
                    workspace.stripMotion = nil
                }
            case (false, _): return editLayout(in: key, recordingHistory: false) { workspace in workspace.stripMotion = nil }
            }
        } ?? []
    }

    // --- [WINDOW_LIFECYCLE]

    mutating func observe(_ snapshot: WindowSnapshot) -> [DesktopEffect] { observe([snapshot]) }

    mutating func observe(_ snapshots: [WindowSnapshot]) -> [DesktopEffect] {
        let observations = snapshots.map { ingest($0) }
        let updates = observations.map { observation in
            let window = observation.window
            let previous = observation.previous
            let home = windowMembership[window.id]
            let destination = observation.reportedMembership ? workspaceKey(for: window) : home
            let oldHome = destination.flatMap { key in rehome(window.id, to: key) }
            let ruled = applyRules(to: window, since: previous?.ruleTarget)
            let currentHome = windowMembership[window.id]
            let changed =
                previous.map { prior in
                    prior.isHidden != window.isHidden || prior.isMinimized != window.isMinimized || prior.isFullscreen != window.isFullscreen || prior.tabGroupID != window.tabGroupID
                        || prior.isSticky != window.isSticky
                } ?? true
            let needsLayout = previous == nil || home != currentHome || changed || previous?.ruleTarget != window.ruleTarget || previous?.nativeMembershipConfirmed != window.nativeMembershipConfirmed
            let outlined = previous.map { prior in prior.frame != window.frame || prior.cornerRadii != window.cornerRadii || changed } == true
            let resizing: [DesktopEffect] =
                switch interactionMode {
                case .dragging(let drag)
                where drag.followsNativeResize && drag.windowID == window.id && !needsLayout && observation.reportedMembership
                    && (drag.split == nil ? previous?.frame.size != window.frame.size : previous?.frame != window.frame):
                    cooperativeResize(window.id, to: window.frame)
                default: []
                }
            let departed = oldHome.flatMap { key in key.surface == currentHome?.surface ? nil : key.surface }
            let arrival = needsLayout ? currentHome : nil
            return (id: window.id, arrival: arrival, obsolete: [observation.retiredSurface, departed].compactMap(\.self), outlined: outlined, effects: ruled + resizing)
        }
        let priorPlacements = pendingWorkspacePlacement?.usedWindows ?? [:]
        let placement = reconcileWorkspacePlacement()
        let restoring = Set(pendingWorkspacePlacement?.usedWindows.compactMap { id, rank in priorPlacements[id] == rank ? nil : id } ?? [])
        let inserted = observations.filter { observation in observation.previous == nil }
        let newIDs = Set(inserted.map(\.window.id))
        let defaults = inserted.flatMap { observation -> [DesktopEffect] in
            let id = observation.window.id
            let opening =
                windows[id].map { current in
                    let attached =
                        current.tabGroupID.map { group in
                            windows.values.contains { peer in peer.pid == current.pid && peer.tabGroupID == group && !newIDs.contains(peer.id) }
                                || workspaceKey(for: current).flatMap { key in projection(for: key)?.nativeTabs.contains(id) } == true
                        } ?? false
                    return current.isVisible && !current.isFullscreen && !attached
                } == true
            return !restoring.contains(id) && opening ? placeNewWindow(id) : []
        }
        var affected = OrderedSet(updates.flatMap(\.obsolete))
        updates.forEach { update in
            switch (update.arrival, windows[update.id]) {
            case (let key?, let current?):
                seed([current], in: key)
                switch (workspaceKey(for: current) == key || restoring.contains(update.id), key.surface) {
                case (true, let surface): affected.append(surface)
                case (false, _): ()
                }
            default: ()
            }
        }
        let layout = affected.flatMap { surface in reconcile(workspaceKey(on: surface), retainingFramesOf: restoring) }
        let notifications: [DesktopEffect] = inserted.isEmpty ? [] : [.syncWindowNotifications(windows.keys.sorted())]
        let outline = focusBorder(affecting: Set(updates.filter(\.outlined).map(\.id)))
        let effects = updates.flatMap(\.effects).compactMap { effect -> DesktopEffect? in
            switch effect {
            case .writeFrames(let requests) where !restoring.isEmpty:
                let remaining = requests.filter { request in !restoring.contains(.init(rawValue: request.windowID)) }
                return remaining.isEmpty ? nil : .writeFrames(remaining)
            default: return effect
            }
        }
        return observations.flatMap(\.retirement) + effects + notifications + placement + defaults + layout + outline
    }

    private mutating func ingest(_ snapshot: WindowSnapshot) -> WindowObservation {
        let nativeMembershipConfirmed = snapshot.nativeMembershipConfirmed
        let replaced = windows[snapshot.id].map { window in window.pid != snapshot.pid || (window.process != nil && snapshot.process != nil && window.process != snapshot.process) } == true
        let retiredSurface = replaced ? windowMembership[snapshot.id]?.surface : nil
        let retired = replaced ? forget(snapshot.id, reconciling: false) : []
        let previous = windows[snapshot.id]
        let home = windowMembership[snapshot.id]
        let protected = layoutParkedWindows.contains(snapshot.id)
        let window = snapshot.with { next in
            next.creationRank = previous?.creationRank ?? nextCreationRank
            switch (protected, nativeMembershipConfirmed, home, previous) {
            case (true, _, let home?, let prior?):
                next.spaceID = home.surface.spaceID
                next.displayID = display(uuid: home.surface.displayUUID)?.id ?? prior.displayID
                next.frame = prior.frame
                next.nativeMembershipConfirmed = prior.nativeMembershipConfirmed
                next.isHidden = prior.isHidden
            case (false, false, _, let prior?):
                next.spaceID = prior.spaceID
                next.displayID = prior.displayID
            case (_, _, _, _): ()
            }
        }
        windows[window.id] = window
        nextCreationRank = max(nextCreationRank, window.creationRank + 1)
        return WindowObservation(window: window, previous: previous, reportedMembership: nativeMembershipConfirmed, retiredSurface: retiredSurface, retirement: retired)
    }

    mutating func observe(_ event: WindowServerEvent) -> [DesktopEffect] {
        switch event {
        case .windowDestroyed(let number): forget(.init(rawValue: number))
        case .windowHidden(let number): conceal(.init(rawValue: number))
        case .windowShown(let number): admit(.init(rawValue: number)) { window in window.isHidden = false } + focusBorder(affecting: [.init(rawValue: number)])
        case .windowAddedToSpace(let space, let number):
            (windows[.init(rawValue: number)].map { current in
                observe(
                    current.with { window in
                        window.spaceID = .init(rawValue: space)
                        window.nativeMembershipConfirmed = true
                    })
            } ?? []) + restoreDeferredStash()
        case .windowRemovedFromSpace(let space, let number): loseNativeMembership(of: .init(rawValue: number), in: .init(rawValue: space))
        case .windowCreated(let number): [.syncWindowNotifications(windows.keys.sorted())] + admit(.init(rawValue: number))
        case .windowMoved(let number), .windowResized(let number), .windowTitleChanged(let number): focusBorder(affecting: [.init(rawValue: number)])
        case .windowReordered: []
        case .activeSpaceChanged: cancelStripSwipe() + restoreDeferredStash() + reconcileVisibleWorkspaces()
        case .frontmostApplicationChanged(let pid): revealStash(of: pid, bundleID: windows.values.first { window in window.pid == pid }?.bundleID)
        case .missionControlChanged(active: true): exitInteractionMode() + [.hideFocusBorder, .hideWorkspaceNavigation]
        case .missionControlChanged(active: false): [focusBorder] + reconcileVisibleWorkspaces()
        case .secureInputChanged(enabled: true): exitInteractionMode()
        case .secureInputChanged(enabled: false): []
        case .applicationUnresponsive(let pid): focusedWindowID.flatMap { id in windows[id]?.pid } == pid ? [.hideFocusBorder] : []
        case .applicationResponsive(let pid): focusedWindowID.flatMap { id in windows[id]?.pid } == pid ? [focusBorder] : []
        }
    }

    private mutating func admit(_ windowID: WindowSnapshot.ID, _ patch: (inout WindowSnapshot) -> Void = { _ in }) -> [DesktopEffect] {
        switch windows[windowID] {
        case let current? where !layoutParkedWindows.contains(windowID):
            let snapshot = current.with(patch)
            windows[windowID] = snapshot
            switch (windowMembership[windowID], workspaceKey(for: snapshot)) {
            case (let home?, let resolved?) where home == resolved: return admit(snapshot)
            case (nil, let resolved?):
                rehome(windowID, to: resolved)
                return admit(snapshot)
            case (_, _): return []
            }
        case let window?: return workspaceKey(for: window).map { key in reconcile(workspaceKey(on: key.surface)) } ?? []
        case nil: return []
        }
    }

    private mutating func admit(_ snapshot: WindowSnapshot) -> [DesktopEffect] {
        windows[snapshot.id] = snapshot
        return windowMembership[snapshot.id].map { key in
            seed([snapshot], in: key)
            return reconcile(workspaceKey(on: key.surface))
        } ?? []
    }

    @discardableResult mutating func rehome(_ windowID: WindowSnapshot.ID, to destination: LogicalWorkspaceKey) -> LogicalWorkspaceKey? {
        switch windowMembership[windowID] {
        case let key? where key != destination:
            let mark: TilingWorkspace<WindowSnapshot.ID>.MemberState? = layoutWorkspaces[key]?.tiling.isFloating(windowID) == true ? .floating : nil
            windowMembership[windowID] = destination
            evict(windowID, from: key)
            switch mark {
            case let state?:
                var workspace = layoutWorkspaces[destination] ?? LogicalWorkspace(policy: policy)
                workspace.tiling = workspace.tiling.settingState(state, for: windowID)
                layoutWorkspaces[destination] = workspace
            case nil: ()
            }
            return key
        case nil:
            windowMembership[windowID] = destination
            return nil
        case .some: return nil
        }
    }

    private mutating func loseNativeMembership(of id: WindowSnapshot.ID, in space: Tagged<Space, UInt64>) -> [DesktopEffect] {
        switch windowMembership[id] {
        case let key? where key.surface.spaceID == space && !layoutParkedWindows.contains(id) && stash.entries[id] == nil && windows[id]?.nativeMembershipConfirmed == true:
            windows[id]?.nativeMembershipConfirmed = false
            evict(id, from: key, retainingFloating: true)
            let focus = focusedWindowID == id ? observeFocus(nil) : []
            return focus + reconcile(workspaceKey(on: key.surface))
        case .some, nil: return []
        }
    }

    private mutating func evict(_ windowID: WindowSnapshot.ID, from key: LogicalWorkspaceKey, retainingFloating: Bool = false) {
        let remove = { (layout: LogicalWorkspace.Layout) -> LogicalWorkspace.Layout in
            let removed = layout.tiling.removing(windowID)
            let tiling = retainingFloating && layout.tiling.isFloating(windowID) ? removed.settingState(.floating, for: windowID) : removed
            return LogicalWorkspace.Layout(mode: layout.mode, tiling: tiling, strip: layout.strip.removingWindow(windowID))
        }
        layoutWorkspaces[key] = layoutWorkspaces[key].map { workspace in
            var next = workspace
            next.layout = remove(workspace.layout)
            next.undo = workspace.undo.map(remove)
            next.redo = workspace.redo.map(remove)
            next.focused = workspace.focused == windowID ? nil : workspace.focused
            next.stripMotion = next.strip == workspace.strip ? workspace.stripMotion : nil
            return next
        }
    }

    private mutating func conceal(_ windowID: WindowSnapshot.ID) -> [DesktopEffect] {
        switch windows[windowID] {
        case let window? where (!window.isHidden || focusedWindowID == windowID) && !layoutParkedWindows.contains(windowID):
            windows[windowID] = window.with { hidden in hidden.isHidden = true }
            let key = windowMembership[windowID]
            return (focusedWindowID == windowID ? observeFocus(nil) : []) + (key.map { key in reconcile(key) } ?? [])
        case .some, nil: return []
        }
    }

    private mutating func forget(_ windowID: WindowSnapshot.ID, reconciling: Bool = true) -> [DesktopEffect] {
        let released = forgetStash([windowID])
        let removed = windows.removeValue(forKey: windowID)
        ledger = ledger.removing(windowID)
        zoneTabs = zoneTabs.compactMapValues { group in group.retaining { id in id != windowID } }
        let home = windowMembership.removeValue(forKey: windowID)
        layoutParkedWindows.remove(windowID)
        scratchpads = scratchpads.filter { _, id in id != windowID }
        let layout: [DesktopEffect] =
            home.map { key in
                evict(windowID, from: key)
                return reconciling ? reconcile(workspaceKey(on: key.surface)) : []
            } ?? []
        let focus = focusedWindowID == windowID ? observeFocus(nil) : []
        let notifications: [DesktopEffect] = removed == nil || !reconciling ? [] : [.syncWindowNotifications(windows.keys.sorted())]
        return released + focus + notifications + layout
    }

    mutating func rejectFocus(_ id: WindowSnapshot.ID, restoring previous: Self) -> LogicalWorkspaceKey? {
        switch (windows[id], previous.windows[id]) {
        case (let window?, let prior?) where window.pid == prior.pid:
            windows[id]?.isHidden = prior.isHidden
            windows[id]?.isMinimized = prior.isMinimized
            zoneTabs = Dictionary(
                uniqueKeysWithValues: zoneTabs.map { slot, group in
                    let prior = previous.zoneTabs[slot]
                    return (slot, group.activeWindowID == id && prior?.windowIDs == group.windowIDs ? prior ?? group : group)
                })
            return workspaceKey(for: window).flatMap { key in
                switch layoutWorkspaces[key] {
                case let current? where current.focused == id:
                    let remembered = previous.layoutWorkspaces[key]?.focused ?? previous.focusedWindowID
                    let member = remembered.flatMap { windows[$0] }.flatMap { candidate in workspaceKey(for: candidate) == key ? candidate.id : nil }
                    layoutWorkspaces[key] = member.map { selected in rememberingLayoutFocus(selected, in: current, on: key) } ?? current
                    layoutWorkspaces[key]?.focused = member
                    return key
                default: return nil
                }
            }
        default: return nil
        }
    }

    mutating func observeFocus(_ candidate: WindowSnapshot.ID?) -> [DesktopEffect] {
        let selected = candidate.flatMap { id in
            windows[id].flatMap { window in
                window.isVisible && (frontmostPID == nil || window.pid == frontmostPID) && !layoutParkedWindows.contains(id) && window.nativeMembershipConfirmed
                    && (window.isSticky || workspaceKey(for: window).map(isWorkspaceVisible) != false) ? window.id : nil
            }
        }
        let previous = exchange(&focusedWindowID, with: selected)
        switch selected {
        case let id? where previous != selected:
            nextMRURank += 1
            windows[id]?.mruRank = -nextMRURank
        default: ()
        }
        let layout =
            selected.flatMap { id -> [DesktopEffect]? in
                windows[id].flatMap { window in workspaceKey(for: window) }.flatMap { key in
                    let workspace = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
                    let steering = interactionMode[case: \.swiping]?.workspace == key
                    return (workspace.stripMotion == nil && !steering ? workspace : nil).map { current in
                        let focused = rememberingLayoutFocus(id, in: current, on: key)
                        layoutWorkspaces[key] = focused
                        return focused != current ? reconcile(key) : []
                    }
                }
            } ?? []
        return (previous == selected ? [] : (previous.map { id in revealStash([(id, .hidden)]) } ?? []) + [focusBorder]) + layout
    }

    func rememberingLayoutFocus(_ id: WindowSnapshot.ID, in current: LogicalWorkspace, on key: LogicalWorkspaceKey) -> LogicalWorkspace {
        var next = current
        next.focused = id
        next.tiling = current.tiling.focusingMember(id)
        let shown = (current.mode ?? policy.defaultLayoutMode) == .strip ? projection(for: key, using: current) : nil
        next.strip =
            shown.flatMap { shown in
                let gap = policy.padding.windowGap
                let width = shown.viewportLength
                let retained = current.strip.oriented(on: shown.primaryAxis, viewportLength: width, gap: gap).focusing(id)
                return shown.strip.map { strip in strip.focusing(id) }.flatMap { focused in
                    let aligned = focused.activeMember == id ? focused.focusingColumn(focused.viewport.activeColumnIndex, viewportWidth: width, gap: gap) : focused
                    return aligned.retainedViewport(in: retained, width: width, gap: gap).map { viewport in retained.scrolling(to: viewport) }
                }
            } ?? current.strip.focusing(id)
        return next
    }

    private mutating func applyRules(to window: WindowSnapshot, since previous: RuleTarget?) -> [DesktopEffect] {
        let matched = (previous == window.ruleTarget ? [] : rules.matching(window.ruleTarget, since: previous)).filter { rule in !(rule.outcome.isOneShot && consumedOneShotRuleIDs.contains(rule.id)) }
        consumedOneShotRuleIDs.formUnion(matched.filter(\.outcome.isOneShot).map(\.id))
        return matched.map(\.outcome).flatMap { (outcome: WindowRuleOutcome) -> [DesktopEffect] in
            let opacity = outcome.opacity.map { value in Float(min(max(DesktopPolicy.Defaults.standard.minimumRuleOpacity, value), 1)) }
            windows[window.id] = windows[window.id]?.with { next in
                next.opacity = opacity ?? next.opacity
                next.isSticky = outcome.stickyAcrossSpaces ?? next.isSticky
            }
            let scratchName = outcome.scratchpadName.flatMap { name in name.isEmpty ? nil : name }
            scratchpads.merge(scratchName.map { name in [name: window.id] } ?? [:]) { _, next in next }
            let updated = windowMembership[window.id].map { key in
                let target = outcome.spaceIndex.map { index in LogicalWorkspaceKey(surface: key.surface, slot: .init(rawValue: max(1, index))) } ?? key
                rehome(window.id, to: target)
                var workspace = layoutWorkspaces[target] ?? LogicalWorkspace(policy: policy)
                workspace.tiling =
                    outcome.manageFloating.map { floating in workspace.tiling.isFloating(window.id) == floating ? workspace.tiling : workspace.tiling.togglingFloating(window.id) } ?? workspace.tiling
                layoutWorkspaces[target] = workspace
                seed(windows[window.id].map { current in [current] } ?? [], in: target)
                return target
            }
            let scratchPark =
                scratchName.flatMap { _ in updated }.map { key -> [DesktopEffect] in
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

extension StripWorkspace {
    fileprivate func retainedViewport(in backing: Self, width: Double, gap: Double) -> ViewportState? {
        columns.dropFirst(viewport.activeColumnIndex).first.flatMap { active in
            backing.columns.firstIndex { column in column.id == active.id }.map { index in
                let retainedStart = backing.columnTracks(viewportWidth: width, gap: gap)[index].start
                let projectedStart = columnTracks(viewportWidth: width, gap: gap)[viewport.activeColumnIndex].start
                return ViewportState(activeColumnIndex: index, viewOffset: viewport.viewOffset + retainedStart - projectedStart)
            }
        }
    }
}
