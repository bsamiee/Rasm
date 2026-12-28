internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Pointer
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct TileDropPlan: Equatable, Sendable {
    let workspace: LogicalWorkspaceKey
    let windowID: WindowSnapshot.ID
    let targetID: WindowSnapshot.ID
    let targetCreationRank: Int
    let zone: DropZone
    let display: Display
    let targetFrame: CGRect
    let previewFrame: CGRect
    let previous: LogicalWorkspace.Layout
    let next: LogicalWorkspace.Layout
    let nextStripColumn: UInt64
}

struct SplitResizePlan: Equatable, Sendable {
    enum Position: Equatable, Sendable {
        case pointer(CGPoint)
        case native(CGRect)
    }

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
                    let boundary = { (frame: CGRect) in frame.divided(atDistance: 0, from: edge.rectEdge).slice }
                    let after = boundary(end)
                    return switch (start.size[keyPath: axis.length], boundary(start)[keyPath: axis.center]) {
                    case (end.size[keyPath: axis.length], _), (_, after[keyPath: axis.center]): current.restoring(divider, from: original)
                    default: current.resizing(divider, to: after.origin, from: boundary(projectedAnchor).origin)
                    }
                } ?? current
            case (.native, .native), (.pointer, .native), (.native, .pointer): current
            }
        }
    }

    func restoring(_ tiling: TilingWorkspace<WindowSnapshot.ID>) -> TilingWorkspace<WindowSnapshot.ID> { dividers.reduce(tiling) { current, divider in current.restoring(divider, from: original) } }
}

struct StripMotion: Equatable, Sendable {
    let revision: UInt64
    let from: StripViewport
    let to: StripViewport
    let initialVelocity: Double
    let dynamics: StripDynamicsPolicy
    let duration: Double
    let targetColumn: UUID
    let geometry: StripWorkspace<WindowSnapshot.ID>.Geometry
    let focusAtEnd: WindowSnapshot.ID?

    func viewport(at elapsed: Double) -> StripViewport {
        StripViewport(activeColumnIndex: from.activeColumnIndex, offset: dynamics.spring.motionSample(from: from.offset, to: to.offset, velocity: initialVelocity, at: elapsed).position)
    }
}

struct StripSwipeState: Equatable, Sendable {
    let workspace: LogicalWorkspaceKey
    let initialViewport: StripViewport
    let originCentroid: CGPoint
    let geometry: StripWorkspace<WindowSnapshot.ID>.Geometry
    let tracker: VelocityEstimator
    let initialVelocity: Double
}

private struct WindowObservation {
    let window: WindowSnapshot
    let previous: WindowSnapshot?
    let reportedMembership: Bool
    let retiredSurface: ZoneSurfaceKey?
    let retirement: [DesktopEffect]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowSnapshot { func settingAlpha(_ alpha: Float) -> DesktopEffect { .setWindowAlpha(windowID: id, pid: pid, ownerConnection: ownerConnection, creationRank: creationRank, alpha: alpha) } }

extension DesktopState {

    // --- [COMMANDS]

    mutating func tile(_ command: WindowCommand.Tile, on target: WindowTarget) -> [DesktopEffect] {
        shownWorkspace(of: target).map { key, shown, id in tile(command, member: id, in: key, over: shown) } ?? []
    }

    private func shownWorkspace(of target: WindowTarget) -> (key: LogicalWorkspaceKey, shown: WorkspaceProjection, member: WindowSnapshot.ID?)? {
        let window = resolveWindow(for: target).flatMap { window in isProjectedVisible(window) && !window.isFullscreen ? window : nil }
        let key = window.flatMap { window in workspaceKey(for: window) } ?? workspaceKey(for: activeSpaceID)
        return key.flatMap { key in isWorkspaceVisible(key) ? projection(for: key).map { shown in (key, shown, window?.id) } : nil }
    }

    private mutating func tile(_ command: WindowCommand.Tile, member: WindowSnapshot.ID?, in key: LogicalWorkspaceKey, over shown: WorkspaceProjection) -> [DesktopEffect] {
        switch (command, member, layoutMode(for: key)) {
        case (.focus(let direction), let id?, _): layoutNeighbor(of: id, direction: direction, in: shown).map { neighbor in selectLayoutMember(neighbor) } ?? []
        case (.move(let direction), let id?, .strip):
            shown.strip?.neighbor(of: id, toward: direction).map { neighbor in editStrip(in: key, over: shown) { strip in strip.moving(id, past: neighbor) } } ?? []
        case (.swap(let direction), let id?, .strip):
            shown.strip?.neighbor(of: id, toward: direction).map { neighbor in editStrip(in: key, over: shown) { strip in strip.swapping(id, with: neighbor) } } ?? []
        case (.move(let direction), let id?, _): drop(id, at: .split(edge: direction), ofNeighborToward: direction, in: key, over: shown)
        case (.swap(let direction), let id?, _): drop(id, at: .centerSwap, ofNeighborToward: direction, in: key, over: shown)
        case (.promote, let id?, .strip): shown.frames[id] == nil ? [] : editStrip(in: key, over: shown) { strip in strip.focusing(id).movingActiveColumn(by: -strip.columns.count) }
        case (.promote, let id?, _): editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.promoting(id) }
        case (.toggleFloating, let id?, _): editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.togglingFloating(id) }
        case (.balance, _, _): editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.balancing() }
        case (.flatten, _, _): editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.flattening() }
        case (.container(let style), _, _): editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.settingContainerStyle(style, containing: member) }
        case (.focus, nil, _), (.move, nil, _), (.swap, nil, _), (.promote, nil, _), (.toggleFloating, nil, _): []
        }
    }

    private mutating func drop(_ id: WindowSnapshot.ID, at zone: DropZone, ofNeighborToward direction: Direction, in key: LogicalWorkspaceKey, over shown: WorkspaceProjection) -> [DesktopEffect] {
        shown.tree?.neighbor(of: id, toward: direction, includingTabs: false).map { neighbor in
            editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.dropping(zone, dragging: id, onto: neighbor) }
        } ?? []
    }

    mutating func editStrip(_ command: WindowCommand.Strip, on target: WindowTarget) -> [DesktopEffect] {
        shownWorkspace(of: target).flatMap { key, shown, _ in
            shown.strip.map { strip -> [DesktopEffect] in
                switch command {
                case .moveColumn(let offset):
                    let limit = strip.columns.count - 1
                    let destination = strip.columns.isEmpty ? nil : strip.columns[min(max(0, strip.viewport.activeColumnIndex + min(max(-limit, offset), limit)), limit)].id
                    return destination.map { destination in
                        editStrip(in: key, over: shown) { strip in strip.columns.index(id: destination).map { index in strip.movingActiveColumn(by: index - strip.viewport.activeColumnIndex) } ?? strip
                        }
                    } ?? []
                case .resizeColumn(let size): return editStrip(in: key, over: shown) { strip in strip.resizingActiveColumn(to: size) }
                case .centerColumn: return moveStrip(in: key, over: shown, to: strip.focusingColumn(alignment: .center), focusing: false)
                case .toggleTabbed: return editStrip(in: key, over: shown) { strip in strip.togglingActiveColumnTabbed() }
                case .consume(let direction): return strip.neighbor(toward: direction).map { neighbor in editStrip(in: key, over: shown) { strip in strip.consuming(neighbor) } } ?? []
                case .expel:
                    return strip.activeMember.flatMap { member in layoutWorkspaces[key].map { workspace in (member, workspace) } }.map { member, current in
                        var next = current
                        let columnID = next.allocateColumnID()
                        let selected = fitted(current.strip, to: shown.bounds).focusing(member)
                        next.strip = selected.expellingActiveMember(columnID: columnID)
                        return next.strip == selected ? [] : editLayout(in: key, focusing: member) { workspace in workspace = next }
                    } ?? []
                }
            }
        } ?? []
    }

    private func layoutNeighbor(of id: WindowSnapshot.ID, direction: Direction, in shown: WorkspaceProjection) -> WindowSnapshot.ID? {
        let tiled = shown.strip?.neighbor(of: id, toward: direction) ?? shown.tree?.neighbor(of: id, toward: direction)
        return tiled
            ?? (shown.frames[id] ?? shown.floatingFrames[id]).flatMap { source in
                source.neighbor(
                    toward: direction, among: orderedWindows.compactMap { window in (shown.frames[window.id] ?? shown.floatingFrames[window.id]).map { frame in (window.id, frame) } },
                    minimumTravel: policy.directionalProjectionThreshold)
            }
    }

    func fitted(_ strip: StripWorkspace<WindowSnapshot.ID>, to bounds: CGRect) -> StripWorkspace<WindowSnapshot.ID> { strip.fitted(to: bounds.size, policy: policy.strip) }

    private mutating func editStrip(in key: LogicalWorkspaceKey, over shown: WorkspaceProjection, _ edit: (StripWorkspace<WindowSnapshot.ID>) -> StripWorkspace<WindowSnapshot.ID>) -> [DesktopEffect] {
        shown.strip?.activeMember.flatMap { member in layoutWorkspaces[key].map { workspace in (member, workspace) } }.map { member, previous in
            let strip = fitted(previous.strip, to: shown.bounds).focusing(member)
            let edited = edit(strip)
            return edited == strip
                ? []
                : editLayout(in: key, focusing: edited.activeMember) { workspace in
                    workspace.stripMotion = nil
                    workspace.strip = edited
                }
        } ?? []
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

    // --- [TILE_DROPS]

    private func shownWorkspace(of window: WindowSnapshot) -> (key: LogicalWorkspaceKey, workspace: LogicalWorkspace, shown: WorkspaceProjection)? {
        workspaceKey(for: window).flatMap { key in
            switch layoutWorkspaces[key] {
            case let workspace? where isWorkspaceVisible(key): projection(for: key).map { (key, workspace, $0) }
            default: nil
            }
        }
    }

    func tileDrop(_ target: DragDropTarget, dragging windowID: WindowSnapshot.ID) -> TileDropPlan? {
        let source = windows[windowID]
        return switch (source, windows[target.id], source.flatMap(shownWorkspace(of:))) {
        case (let source?, let destination?, let (key, workspace, shown)?)
        where source.id != destination.id && !source.isFullscreen && stash[id: source.id] == nil && managed[source.id]?.isParked != true && destination.matches(target.window)
            && (target.creationRank ?? destination.creationRank) == destination.creationRank && destination.nativeMembershipConfirmed && managed[destination.id]?.isParked != true
            && isProjectedVisible(source, in: key, using: shown) && shown.frames[destination.id] != nil:
            tileDrop(target.zone, dragging: source.id, onto: destination, on: shown, in: key, from: workspace)
        default: nil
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
            next.tiling = workspace.tiling.dropping(zone, dragging: windowID, onto: targetID)
            let eligible = Set(tree.windowIDs).union([windowID])
            destination = next.tiling == workspace.tiling ? nil : next.tiling.tiled(where: eligible.contains)?.frames(in: shown.bounds, gap: gap, minimumSize: policy.minimumWindowSize)[windowID]
        case (nil, let strip?):
            let original = fitted(workspace.strip, to: shown.bounds)
            let columnID = next.allocateColumnID()
            let floated = workspace.tiling.states[windowID] == .floating
            let edited = zone == .centerSwap && floated ? original : original.dropping(zone, dragging: windowID, onto: targetID, newColumnID: columnID, stackLimit: policy.maximumTileStack)
            next.tiling = floated ? workspace.tiling.togglingFloating(windowID) : workspace.tiling
            next.strip = edited.focusingColumn()
            let eligible = Set(strip.columns.flatMap(\.members)).union([windowID])
            destination = edited == original ? nil : next.strip.retaining(eligible.contains).frames(from: shown.bounds.origin)[windowID]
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
        let source = windows[plan.windowID].flatMap { window in isProjectedVisible(window) && !window.isFullscreen && stash[id: window.id] == nil ? workspaceKey(for: window) : nil }
        let current = layoutWorkspaces[plan.workspace]
        return windows[plan.targetID]?.creationRank == plan.targetCreationRank && shown?.display == plan.display && shown?.frames[plan.targetID] == plan.targetFrame && source == plan.workspace
            && current?.layout == plan.previous && isWorkspaceVisible(plan.workspace)
            ? editLayout(in: plan.workspace, focusing: plan.windowID) { workspace in
                workspace.layout = plan.next
                workspace.nextStripColumn = plan.nextStripColumn
                workspace.stripMotion = nil
            } : []
    }

    // --- [SPLIT_RESIZING]

    func splitResize(for window: WindowSnapshot, using grip: DragGrip, from anchor: CGRect) -> SplitResizePlan? {
        let resize: (edges: Set<Direction>, origin: SplitResizePlan.Position, hit: CGPoint?)
        switch grip.kind {
        case .move: return nil
        case .resize(let edges) where !grip.isModifierDrag: resize = (edges, .native(anchor), grip.origin)
        case .resize(let edges) where edges.isEmpty: resize = (edges, .pointer(grip.origin), grip.origin)
        case .resize(let edges): resize = (edges, .pointer(grip.origin), nil)
        }
        return shownWorkspace(of: window).flatMap { key, workspace, shown in
            switch (shown.tree, shown.frames[window.id]) {
            case (let tree?, let frame?):
                let reach = (settings.input.eventTap.drag ?? .default).resizeEdgeTolerance
                let dividers = Direction.allCases.filter { edge in resize.edges.isEmpty || resize.edges.contains(edge) }.compactMap { edge in
                    tree.divider(
                        at: resize.hit, in: shown.bounds, gap: policy.padding.windowGap, minimumSize: policy.minimumWindowSize, tolerance: reach, for: window.id, touching: edge, windowFrame: anchor)
                }
                return dividers.first.map { _ in SplitResizePlan(workspace: key, windowID: window.id, original: workspace.tiling, dividers: dividers, origin: resize.origin, projectedAnchor: frame) }
            default: return nil
            }
        }
    }

    mutating func resizeSplit(_ plan: SplitResizePlan, to position: SplitResizePlan.Position) -> [DesktopEffect] {
        let current = windows[plan.windowID].flatMap { window in workspaceKey(for: window) == plan.workspace && !window.isFullscreen ? window : nil }
        let mode = layoutMode(for: plan.workspace)
        switch (current, mode) {
        case (let window?, .bsp), (let window?, .dwindle), (let window?, .containers):
            return window.isVisible && isWorkspaceVisible(plan.workspace) && stash[id: window.id] == nil && layoutWorkspaces[plan.workspace]?.tiling.states[window.id] != .floating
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
        layoutWorkspaces[plan.workspace] = layoutWorkspaces[plan.workspace].map { current in
            let before = plan.restoring(current.tiling)
            return current.recording(before: .init(mode: current.mode, tiling: before, strip: current.strip), depth: policy.undoDepth)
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
            layoutWorkspaces[key] = workspace.recording(before: before, depth: policy.undoDepth)
            seed(members, in: key)
            let current = layoutWorkspaces[key] ?? workspace
            let preferred = focused ?? current.focused ?? (mode == .strip ? projection(for: key)?.strip?.activeMember : nil)
            layoutWorkspaces[key] = preferred.map { id in rememberingLayoutFocus(id, in: current, on: key) } ?? current
            let visible = workspaceKey(on: key.surface)
            return visible == key ? reconcile(key) + (focused.flatMap { id in windows[id] }.map { isProjectedVisible($0) } == false ? observeFocus(nil) : []) : []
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

    mutating func reconcileVisibleWorkspaces(excluding surface: ZoneSurfaceKey? = nil) -> [DesktopEffect] {
        displays.filter { display in activeSpaceByDisplay[display.uuid] != nil }.map(surfaceKey(for:)).filter { key in key != surface }.flatMap { key in reconcile(workspaceKey(on: key)) }
    }

    mutating func reconcile(
        _ key: LogicalWorkspaceKey, focusing member: WindowSnapshot.ID? = nil, explicitly: Bool = false, includingDragged: Bool = false, retainingFramesOf restoring: Set<WindowSnapshot.ID> = [],
        using projected: WorkspaceProjection? = nil, afterParking plannedParking: Set<WindowSnapshot.ID> = [], relocating moved: Set<WindowSnapshot.ID> = []
    ) -> [DesktopEffect] {
        switch projected ?? projection(for: key) {
        case let shown? where isWorkspaceVisible(key):
            let background = windows.values.filter { window in
                let home = workspaceKey(for: window)
                return home?.surface == key.surface && home != key && !window.isSticky && !isScratchpad(window.id) && window.isVisible && !window.isFullscreen
            }.map(\.id)
            let shouldPark = shown.temporarilyParked.union(background)
            let parkedHere = parkedWindows.union(plannedParking).filter { id in managed[id]?.home?.surface == key.surface && !isScratchpad(id) }
            let revealing = parkedHere.subtracting(shouldPark)
            let unparked: [DesktopEffect] = revealing.sorted().map { id in .unparkWindow(windowID: id, targetSpaceID: key.surface.spaceID) }
            let parked = shouldPark.subtracting(parkedHere).sorted().compactMap { id in windows[id] }.map(parking)
            let dragging = includingDragged ? nil : interactionMode[case: \.dragging]?.windowID
            let transferred = revealing.union(moved)
            let frames = shown.frames.merging(shown.floatingFrames.filter { id, _ in transferred.contains(id) }) { tiled, _ in tiled }
            let writes = commitFrames(frames.filter { id, _ in id != dragging && !restoring.contains(id) }, on: shown.display, history: .skip, reasserting: transferred)
            let selection = member.flatMap { id in explicitly || shown.frames[id] != nil || shown.floatingFrames[id] != nil ? id : nil }
            let focused = explicitly || selection != focusedWindowID ? focus(selection) : []
            return unparked + writes + focused + parked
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
        let invalidatedMotion = next.strip.columns != previous.strip.columns || next.tiling.states != previous.tiling.states
        next.stripMotion = invalidatedMotion ? nil : next.stripMotion
        let focused = member.map { id in rememberingLayoutFocus(id, in: next, on: key) } ?? next
        let changed = focused != previous
        layoutWorkspaces[key] = changed ? (recordingHistory ? focused.recording(before: previous.layout, depth: policy.undoDepth) : focused) : layoutWorkspaces[key]
        let retainedFrames = Set([retained].compactMap(\.self))
        return changed || member.map({ id in focusedWindowID != id }) == true ? reconcile(key, focusing: member, includingDragged: includingDragged, retainingFramesOf: retainedFrames) : []
    }

    mutating func seed(_ arrivals: [WindowSnapshot], in key: LogicalWorkspaceKey) {
        var workspace = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
        let mode = workspace.mode ?? policy.defaultLayoutMode
        arrivals.filter { window in managed[window.id]?.home == nil }.forEach { window in managed[window.id, default: ManagedWindow()].home = key }
        let candidates = arrivals.filter { window in
            managed[window.id]?.home == key && window.nativeMembershipConfirmed && window.isVisible && !window.isFullscreen && !window.isSticky && !isScratchpad(window.id)
        }
        switch mode {
        case .float: ()
        case .bsp, .dwindle, .containers:
            let known = Set(workspace.tiling.root?.windowIDs ?? [])
            let arriving = candidates.filter { window in !known.contains(window.id) }
            let shown = arriving.isEmpty ? nil : projection(for: key)
            let focused = workspace.focused.flatMap { id in shown?.tree?.contains(id) == true ? id : nil }
            let members = Set((shown?.tree?.windowIDs ?? []) + arriving.map(\.id))
            workspace.tiling =
                arriving.reduce((workspace.tiling, shown?.tree?.windowIDs.last)) { state, window in
                    let anchor = focused ?? state.1
                    let tiles = shown.flatMap { shown in state.0.tiled(where: members.contains)?.frames(in: shown.bounds, gap: policy.padding.windowGap, minimumSize: policy.minimumWindowSize) }
                    let tile = anchor.flatMap { id in tiles?[id] } ?? shown?.bounds ?? window.frame
                    let axis = LayoutAxis(splitting: mode == .dwindle ? window.frame : tile)
                    let next = state.0.inserting(window.id, beside: anchor, axis: axis)
                    let tiling: TilingWorkspace<WindowSnapshot.ID> =
                        switch (mode, next.root) {
                        case (.containers, .container(let container)?) where container.arrangement.style != nil: next
                        case (.containers, _): next.settingContainerStyle(.tiles)
                        case (_, _): next
                        }
                    return (tiling, tiling.states[window.id] == .floating ? anchor : window.id)
                }.0
        case .strip:
            let existing = Set(workspace.strip.columns.flatMap(\.members))
            let fresh = candidates.filter { window in !existing.contains(window.id) }
            let original = workspace.strip
            workspace.strip = display(uuid: key.surface.displayUUID).map { display in fitted(original, to: display.paddedBounds(using: policy.padding)) } ?? original
            fresh.forEach { window in
                let columnID = workspace.allocateColumnID()
                workspace.strip = workspace.strip.insertingColumn(StripColumn(members: [window.id], id: columnID))
            }
            workspace.strip = fresh.isEmpty ? workspace.strip : workspace.strip.focusingColumn()
            workspace.stripMotion = original == workspace.strip ? workspace.stripMotion : nil
        }
        layoutWorkspaces[key] = workspace
    }

    // --- [STRIP_CAMERA]

    mutating func beginStripSwipe(_ gesture: TrackpadGestureEvent, sign: Double) -> [DesktopEffect] {
        let key = workspaceKey(for: activeSpaceID).flatMap { key in isWorkspaceVisible(key) ? key : nil }
        let shown = key.flatMap { key in projection(for: key) }
        switch (gesture.kind, key, shown, shown?.stripGeometry, key.flatMap { key in layoutWorkspaces[key] }) {
        case (.swipe(let direction, _), let key?, let shown?, let geometry?, let current?) where shown.strip?.activeColumn != nil && direction.axis == shown.strip?.axis:
            let camera = fitted(current.strip, to: shown.bounds)
            layoutWorkspaces[key]?.strip = camera
            layoutWorkspaces[key]?.stripMotion = nil
            interactionMode = .swiping(
                StripSwipeState(
                    workspace: key, initialViewport: camera.viewport, originCentroid: gesture.centroid, geometry: geometry,
                    tracker: VelocityEstimator(policy.stripDynamics.velocity).recording(.zero, at: gesture.timestamp / .seconds(1)), initialVelocity: sign * gesture.velocity * camera.viewportLength))
        case (_, _, _, _, _): ()
        }
        return []
    }

    mutating func steerStrip(_ swipe: StripSwipeState, with gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        let projected = isWorkspaceVisible(swipe.workspace) ? projection(for: swipe.workspace) : nil
        switch (gesture.kind, projected, projected?.strip, projected?.stripGeometry, layoutWorkspaces[swipe.workspace]?.strip.viewport) {
        case (.swipe(let direction, _), let shown?, let strip?, let geometry?, let retained?) where direction.axis == strip.axis && strip.activeColumn != nil:
            let dynamics = policy.stripDynamics
            let normalized = strip.axis == .horizontal ? swipe.originCentroid.x - gesture.centroid.x : gesture.centroid.y - swipe.originCentroid.y
            let travel = normalized * strip.viewportLength
            let time = gesture.timestamp / .seconds(1)
            let shift = retained.offset - strip.viewport.offset
            let limit = strip.tracks.last?.start ?? 0
            let offset = dynamics.rubberBand.clampedOffset(swipe.initialViewport.offset - shift + travel, within: 0...limit, dimension: strip.viewportLength)
            switch gesture.phase {
            case .changed:
                interactionMode = .swiping(
                    StripSwipeState(
                        workspace: swipe.workspace, initialViewport: swipe.initialViewport, originCentroid: swipe.originCentroid, geometry: geometry,
                        tracker: swipe.tracker.recording(CGPoint(x: travel, y: 0), at: time), initialVelocity: swipe.initialVelocity))
                return editLayout(in: swipe.workspace, recordingHistory: false) { workspace in
                    workspace.strip = workspace.strip.scrolling(to: StripViewport(activeColumnIndex: retained.activeColumnIndex, offset: offset + shift))
                }
            case .ended:
                let velocity = swipe.tracker.velocity(releasedAt: CGPoint(x: travel, y: 0), time: time).map { released in Double(released.dx) } ?? swipe.initialVelocity
                let camera = strip.scrolling(to: StripViewport(activeColumnIndex: strip.viewport.activeColumnIndex, offset: offset))
                let target = camera.settling(velocity: velocity, dynamics: dynamics)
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
            let target = shown.strip.flatMap { strip in strip.columns.index(id: columnID).map { index in strip.focusingColumn(index, alignment: .center) } }
            return moveStrip(in: key, over: shown, to: target, focusing: true)
        } ?? []
    }

    private mutating func moveStrip(in key: LogicalWorkspaceKey, over shown: WorkspaceProjection, to projected: StripWorkspace<WindowSnapshot.ID>?, focusing: Bool) -> [DesktopEffect] {
        let dynamics = policy.stripDynamics
        switch (layoutWorkspaces[key], projected, projected?.activeColumn?.id, shown.stripGeometry) {
        case (let workspace?, let projected?, let columnID?, let geometry?):
            let stored = fitted(workspace.strip, to: shown.bounds)
            return (stored.following(projected)?.viewport).map { target in
                let duration = dynamics.settlingDuration(from: stored.viewport.offset, to: target.offset, velocity: target.velocity)
                let next = StripMotion(
                    revision: workspace.motionRevision + 1, from: stored.viewport, to: StripViewport(activeColumnIndex: target.activeColumnIndex, offset: target.offset),
                    initialVelocity: target.velocity, dynamics: dynamics, duration: duration, targetColumn: columnID, geometry: geometry, focusAtEnd: focusing ? projected.activeMember : nil)
                layoutWorkspaces[key]?.strip = stored
                layoutWorkspaces[key]?.motionRevision = next.revision
                layoutWorkspaces[key]?.stripMotion = next
                return next.duration > 0 ? [] : advanceStripMotion(for: key, expected: next, elapsed: 0)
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
            let valid = shown?.stripGeometry == expected.geometry && shown?.strip?.columns.index(id: expected.targetColumn) != nil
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
            let home = managed[window.id]?.home
            let destination = observation.reportedMembership ? workspaceKey(for: window) : home
            let oldHome = destination.flatMap { key in rehome(window.id, to: key) }
            let ruled = applyRules(to: window, since: previous?.ruleTarget)
            let currentHome = managed[window.id]?.home
            let changed =
                previous.map { prior in
                    prior.isHidden != window.isHidden || prior.isMinimized != window.isMinimized || prior.isFullscreen != window.isFullscreen || prior.tabGroupID != window.tabGroupID
                        || prior.isSticky != window.isSticky
                } ?? true
            let needsLayout = previous == nil || home != currentHome || changed || previous?.ruleTarget != window.ruleTarget || previous?.nativeMembershipConfirmed != window.nativeMembershipConfirmed
            let resizing: [DesktopEffect] =
                switch previous {
                case let prior? where !needsLayout && observation.reportedMembership: followNativeResize(of: window, after: prior.frame)
                default: []
                }
            let departed = oldHome.flatMap { key in key.surface == currentHome?.surface ? nil : key.surface }
            let arrival = needsLayout ? currentHome : nil
            return (id: window.id, arrival: arrival, obsolete: [observation.retiredSurface, departed].compactMap(\.self), effects: ruled + resizing)
        }
        let membership = observations.first { observation in observation.window.nativeMembershipConfirmed && observation.previous?.nativeMembershipConfirmed == false }
        let deferred = membership.map { _ in restoreDeferredStash() } ?? []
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
        let effects = updates.flatMap(\.effects).compactMap { effect -> DesktopEffect? in
            switch effect {
            case .writeFrames(let requests) where !restoring.isEmpty:
                let remaining = requests.filter { request in !restoring.contains(.init(rawValue: request.windowID)) }
                return remaining.isEmpty ? nil : .writeFrames(remaining)
            default: return effect
            }
        }
        return [observations.flatMap(\.retirement), effects, deferred, placement, defaults, layout].flatMap(\.self)
    }

    mutating func restack(_ front: [WindowSnapshot.ID]) -> [DesktopEffect] {
        let listed = Dictionary(zip(front, 0...), uniquingKeysWith: min)
        let behind = windows.values.filter { window in listed[window.id] == nil }.sorted { lhs, rhs in (lhs.stackingOrder, lhs.id) < (rhs.stackingOrder, rhs.id) }
        let ranks = listed.merging(zip(behind.map(\.id), front.count...)) { listed, _ in listed }
        windows = windows.mapValues { window in window.with { window in window.stackingOrder = ranks[window.id] ?? window.stackingOrder } }
        return []
    }

    private mutating func ingest(_ snapshot: WindowSnapshot) -> WindowObservation {
        let nativeMembershipConfirmed = snapshot.nativeMembershipConfirmed
        let replaced =
            windows[snapshot.id].map { window in
                window.pid != snapshot.pid || (window.process != nil && snapshot.process != nil && window.process != snapshot.process)
                    || (window.ownerConnection != nil && snapshot.ownerConnection != nil && window.ownerConnection != snapshot.ownerConnection)
            } == true
        let retiredSurface = replaced ? managed[snapshot.id]?.home?.surface : nil
        let retired = replaced ? forget(snapshot.id, reconciling: false) : []
        let previous = windows[snapshot.id]
        let home = managed[snapshot.id]?.home
        let protected = managed[snapshot.id]?.isParked == true
        let window = snapshot.with { next in
            next.creationRank = previous?.creationRank ?? nextCreationRank
            next.process = next.process ?? previous?.process
            next.ownerConnection = next.ownerConnection ?? previous?.ownerConnection
            next.stickyByRule = previous?.stickyByRule
            next.isSticky = next.stickyByRule ?? next.isSticky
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

    private mutating func applyRules(to window: WindowSnapshot, since previous: RuleTarget?) -> [DesktopEffect] {
        let matched = (previous == window.ruleTarget ? [] : rules.matching(window.ruleTarget, since: previous)).filter { rule in !(rule.outcome.isOneShot && consumedOneShotRuleIDs.contains(rule.id)) }
        consumedOneShotRuleIDs.formUnion(matched.filter(\.outcome.isOneShot).map(\.id))
        return matched.map(\.outcome).flatMap { (outcome: WindowRuleOutcome) -> [DesktopEffect] in
            let opacity = outcome.opacity.map { value in Float(min(max(policy.minimumRuleOpacity, value), 1)) }
            windows[window.id] = windows[window.id]?.with { next in
                next.opacity = opacity ?? next.opacity
                next.stickyByRule = outcome.stickyAcrossSpaces ?? next.stickyByRule
                next.isSticky = next.stickyByRule ?? next.isSticky
            }
            let scratchName = outcome.scratchpadName.flatMap { name in name.isEmpty ? nil : name }
            switch scratchName {
            case let name?: assignScratchpad(name, to: window.id)
            case nil: ()
            }
            let updated = managed[window.id]?.home.map { key in
                let target = outcome.workspaceSlot.map { slot in LogicalWorkspaceKey(surface: key.surface, slot: max(1, slot)) } ?? key
                rehome(window.id, to: target)
                var workspace = layoutWorkspaces[target] ?? LogicalWorkspace(policy: policy)
                workspace.tiling =
                    outcome.manageFloating.map { floating in (workspace.tiling.states[window.id] == .floating) == floating ? workspace.tiling : workspace.tiling.togglingFloating(window.id) }
                    ?? workspace.tiling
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
            let commands: [WindowCommand] = [outcome.displayIndex.map { index in .display(.index(slot: index)) }, outcome.zoneIndex.map { index in .place(.zone(index: index)) }, outcome.command]
                .compactMap(\.self)
            let appearance = opacity.map { [window.settingAlpha($0)] } ?? []
            return appearance + scratchPark + commands.flatMap { command in execute(command, on: .window(id: window.id)) }
        }
    }

    mutating func observe(_ event: WindowServerEvent) -> [DesktopEffect] {
        switch event {
        case .window(let number, .destroyed): forget(.init(rawValue: number))
        case .window(let number, .hidden): conceal(.init(rawValue: number))
        case .window(let number, .shown): admit(.init(rawValue: number)) { window in window.isHidden = false }
        case .window(_, .addedToSpace): restoreDeferredStash()
        case .window(let number, .created): admit(.init(rawValue: number))
        case .window(_, .removedFromSpace), .window(_, .moved), .window(_, .resized), .window(_, .titleChanged), .window(_, .reordered): []
        case .activeSpaceChanged: cancelStripSwipe() + restoreDeferredStash() + reconcileVisibleWorkspaces()
        case .frontmostApplicationChanged(let pid): revealStash(of: pid, bundleID: windows.values.first { window in window.pid == pid }?.bundleID)
        case .missionControlChanged(let isActive): cover(isActive)
        case .secureInputChanged(enabled: true): interruptInput()
        case .secureInputChanged(enabled: false): []
        case .application(let pid, let isResponsive): mark(pid, isResponsive: isResponsive)
        }
    }

    private mutating func cover(_ isMissionControlActive: Bool) -> [DesktopEffect] {
        self.isMissionControlActive = isMissionControlActive
        return isMissionControlActive ? interruptInput() : reconcileVisibleWorkspaces()
    }

    private mutating func interruptInput() -> [DesktopEffect] {
        activeGesture = nil
        hover = HoveredWindow()
        return exitInteractionMode()
    }

    private mutating func mark(_ pid: pid_t, isResponsive: Bool) -> [DesktopEffect] {
        unresponsive = isResponsive ? unresponsive.subtracting([pid]) : unresponsive.union([pid])
        return []
    }

    private mutating func admit(_ windowID: WindowSnapshot.ID, _ patch: (inout WindowSnapshot) -> Void = { _ in }) -> [DesktopEffect] {
        switch windows[windowID] {
        case let current? where managed[windowID]?.isParked != true:
            let snapshot = current.with(patch)
            windows[windowID] = snapshot
            switch (managed[windowID]?.home, workspaceKey(for: snapshot)) {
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
        return managed[snapshot.id]?.home.map { key in
            seed([snapshot], in: key)
            return reconcile(workspaceKey(on: key.surface))
        } ?? []
    }

    @discardableResult mutating func rehome(_ windowID: WindowSnapshot.ID, to destination: LogicalWorkspaceKey) -> LogicalWorkspaceKey? {
        switch managed[windowID]?.home {
        case let key? where key != destination:
            let mark: TilingWorkspace<WindowSnapshot.ID>.WindowState? = layoutWorkspaces[key]?.tiling.states[windowID] == .floating ? .floating : nil
            managed[windowID, default: ManagedWindow()].home = destination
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
            managed[windowID, default: ManagedWindow()].home = destination
            return nil
        case .some: return nil
        }
    }

    private mutating func evict(_ windowID: WindowSnapshot.ID, from key: LogicalWorkspaceKey) {
        let remove = { (layout: LogicalWorkspace.Layout) -> LogicalWorkspace.Layout in
            LogicalWorkspace.Layout(mode: layout.mode, tiling: layout.tiling.removing(windowID), strip: layout.strip.retaining { member in member != windowID })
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
        case let window? where (!window.isHidden || focusedWindowID == windowID) && managed[windowID]?.isParked != true:
            windows[windowID] = window.with { hidden in hidden.isHidden = true }
            let key = managed[windowID]?.home
            return retireDrag(involving: windowID) + (focusedWindowID == windowID ? observeFocus(nil) : []) + (key.map { key in reconcile(key) } ?? [])
        case .some, nil: return []
        }
    }

    private mutating func forget(_ windowID: WindowSnapshot.ID, reconciling: Bool = true) -> [DesktopEffect] {
        forgetStash([windowID])
        hover.window = hover.window == windowID ? nil : hover.window
        windows[windowID] = nil
        let drag = retireDrag(involving: windowID)
        zoneTabs = zoneTabs.compactMapValues { group in group.retaining { id in id != windowID } }
        let home = managed.removeValue(forKey: windowID)?.home
        let layout: [DesktopEffect] =
            home.map { key in
                evict(windowID, from: key)
                return reconciling ? reconcile(workspaceKey(on: key.surface)) : []
            } ?? []
        let focus = focusedWindowID == windowID ? observeFocus(nil) : []
        return drag + focus + layout
    }

    // --- [FOCUS]

    mutating func rejectFocus(_ id: WindowSnapshot.ID, restoring previous: Self) -> LogicalWorkspaceKey? {
        switch (windows[id], previous.windows[id]) {
        case (let window?, let prior?) where window.pid == prior.pid && window.creationRank == prior.creationRank:
            windows[id]?.isHidden = prior.isHidden
            windows[id]?.isMinimized = prior.isMinimized
            zoneTabs = zoneTabs.mapKeyedValues { slot, group in
                switch previous.zoneTabs[slot] {
                case let prior? where group.activeWindowID == id && prior.windowIDs == group.windowIDs: prior
                default: group
                }
            }
            return workspaceKey(for: window).flatMap { key in
                switch layoutWorkspaces[key] {
                case let current? where current.focused == id:
                    let remembered = previous.layoutWorkspaces[key]?.focused ?? previous.focusedWindowID
                    let member: WindowSnapshot.ID? =
                        switch remembered.flatMap({ windows[$0] }) {
                        case let candidate? where previous.windows[candidate.id]?.creationRank == candidate.creationRank && workspaceKey(for: candidate) == key: candidate.id
                        default: nil
                        }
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
                window.isVisible && (frontmostPID == nil || window.pid == frontmostPID) && managed[id]?.isParked != true && window.nativeMembershipConfirmed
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
        return (previous == selected ? [] : previous.map { id in revealStash([(id, .hidden)]) } ?? []) + layout
    }

    func rememberingLayoutFocus(_ id: WindowSnapshot.ID, in current: LogicalWorkspace, on key: LogicalWorkspaceKey) -> LogicalWorkspace {
        var next = current
        next.focused = id
        next.tiling = current.tiling.focusing(id)
        let shown = (current.mode ?? policy.defaultLayoutMode) == .strip ? projection(for: key, using: current) : nil
        next.strip =
            shown.flatMap { shown in
                shown.strip.map { strip in strip.focusing(id) }.flatMap { focused in
                    fitted(current.strip, to: shown.bounds).focusing(id).following(focused.activeMember == id ? focused.focusingColumn() : focused)
                }
            } ?? current.strip.focusing(id)
        return next
    }
}
