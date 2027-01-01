internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Pointer
internal import Tagged
internal import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct TileDropPlan: Equatable, Sendable {
    let workspace: LogicalWorkspaceKey
    let source: WindowSnapshot
    let guide: WindowSnapshot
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
    let window: WindowSnapshot
    let participants: [WindowSnapshot.ID: WindowSnapshot]
    let original: TilingWorkspace<WindowSnapshot.ID>
    let dividers: [TilingNode<WindowSnapshot.ID>.Divider]
    let origin: Position
    let projectedAnchor: CGRect

    var nativeAnchor: WindowSnapshot.ID? {
        switch origin {
        case .pointer: nil
        case .native: window.id
        }
    }

    func resizing(_ tiling: TilingWorkspace<WindowSnapshot.ID>, to position: Position) -> TilingWorkspace<WindowSnapshot.ID> {
        dividers.reduce(tiling) { current, divider in
            switch (origin, position) {
            case (.pointer(let start), .pointer(let end)): current.resizing(divider, to: end, from: start)
            case (.native(let start), .native(let end)) where start.isFiniteNonEmpty && end.isFiniteNonEmpty:
                divider.edge(for: window.id).map { edge in
                    let axis = divider.axis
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
    let display: Display
    let from: StripViewport
    let to: StripViewport
    let initialVelocity: Double
    let dynamics: StripDynamicsPolicy
    let duration: Double
    let targetColumn: UUID
    let geometry: StripWorkspace<WindowSnapshot.ID>.Geometry
    let focusAtEnd: WindowSnapshot?
    var elapsed: Double?

    func viewport(at elapsed: Double) -> StripViewport {
        StripViewport(activeColumnIndex: from.activeColumnIndex, offset: dynamics.spring.motionSample(from: from.offset, to: to.offset, velocity: initialVelocity, at: elapsed).position)
    }
}

struct StripSwipeState: Editable, Equatable, Sendable {
    struct Launch: Equatable, Sendable {
        let velocity: Double
        let at: Duration
    }

    let workspace: LogicalWorkspaceKey
    let display: Display
    let initial: StripWorkspace<WindowSnapshot.ID>
    var viewport: StripViewport
    let originCentroid: CGPoint
    var geometry: StripWorkspace<WindowSnapshot.ID>.Geometry
    var tracker: VelocityEstimator
    var opening: Launch?

    func owns(_ strip: StripWorkspace<WindowSnapshot.ID>) -> Bool { strip.viewport == viewport && strip.columns == initial.columns }

    func velocity(releasedAt travel: Double, time: Duration, within span: Duration) -> Double {
        tracker.velocity(releasedAt: CGPoint(x: travel, y: 0), time: time).map { released in Double(released.dx) } ?? opening.flatMap { opening in
            opening.at <= time && time <= opening.at + span ? opening.velocity : nil
        } ?? 0
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StripWorkspace {
    fileprivate func project(_ vector: CGVector) -> Double {
        switch axis {
        case .horizontal: -vector.dx * viewportLength
        case .vertical: vector.dy * viewportLength
        }
    }
}

extension DesktopState {

    // --- [COMMANDS]

    mutating func tile(_ command: WindowCommand.Tile, on window: WindowSnapshot?) -> [DesktopEffect] {
        shownWorkspace(around: window).map { key, shown, id in tile(command, member: id, in: key, over: shown) } ?? []
    }

    mutating func editStrip(_ command: WindowCommand.Strip, on window: WindowSnapshot?) -> [DesktopEffect] {
        shownWorkspace(around: window).flatMap { key, shown, _ in
            shown.strip.map { strip -> [DesktopEffect] in
                switch command {
                case .moveColumn(let offset):
                    let destination = strip.columns.dropFirst(strip.destinationIndex(offsetBy: offset)).first?.id
                    return editStrip(in: key, over: shown) { strip in
                        destination.flatMap { id in strip.columns.index(id: id) }.map { index in strip.movingActiveColumn(by: index - strip.viewport.activeColumnIndex) } ?? strip
                    }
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

    mutating func selectLayoutMember(_ id: WindowSnapshot.ID, in key: LogicalWorkspaceKey, over shown: WorkspaceProjection) -> [DesktopEffect] {
        shown[id] != nil || shown.backgroundTabs[id] != nil || shown.offscreen.contains(id)
            ? editLayout(in: key, focusing: id, recordingHistory: false) { workspace in workspace.stripMotion = nil } : []
    }

    func fitted(_ strip: StripWorkspace<WindowSnapshot.ID>, to bounds: CGRect) -> StripWorkspace<WindowSnapshot.ID> { strip.fitted(to: bounds.size, policy: policy.strip) }

    private func shownWorkspace(around anchor: WindowSnapshot?) -> (key: LogicalWorkspaceKey, shown: WorkspaceProjection, member: WindowSnapshot.ID?)? {
        let source = anchor.flatMap(workspaceKey(for:))
        let shown = source.flatMap { isWorkspaceVisible($0) ? projection(for: $0) : nil }
        let member = anchor.flatMap { !$0.isFullscreen && isProjectedVisible($0, in: source, using: shown) ? $0.id : nil }
        let key = (member == nil ? nil : source) ?? workspaceKey(for: activeSpaceID)
        return key.flatMap { key in
            let workspace = key == source ? shown : isWorkspaceVisible(key) ? projection(for: key) : nil
            return workspace.map { (key, $0, member) }
        }
    }

    private mutating func tile(_ command: WindowCommand.Tile, member: WindowSnapshot.ID?, in key: LogicalWorkspaceKey, over shown: WorkspaceProjection) -> [DesktopEffect] {
        switch (command, member, layoutMode(for: key)) {
        case (.focus(let direction), let id?, _): layoutNeighbor(of: id, direction: direction, in: shown).map { selectLayoutMember($0, in: key, over: shown) } ?? []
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

    private func layoutNeighbor(of id: WindowSnapshot.ID, direction: Direction, in shown: WorkspaceProjection) -> WindowSnapshot.ID? {
        let tiled = shown.strip?.neighbor(of: id, toward: direction) ?? shown.tree?.neighbor(of: id, toward: direction)
        return tiled
            ?? shown[id].flatMap { source in
                source.neighbor(
                    toward: direction, among: orderedWindows.compactMap { window in shown[window.id].map { frame in (window.id, frame) } }, minimumTravel: policy.directionalProjectionThreshold)
            }
    }

    private mutating func drop(_ id: WindowSnapshot.ID, at zone: DropZone, ofNeighborToward direction: Direction, in key: LogicalWorkspaceKey, over shown: WorkspaceProjection) -> [DesktopEffect] {
        shown.tree?.neighbor(of: id, toward: direction, includingTabs: false).map { neighbor in
            editLayout(in: key) { workspace in workspace.tiling = workspace.tiling.dropping(zone, dragging: id, onto: neighbor) }
        } ?? []
    }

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

    // --- [TILE_DROPS]

    func tileDrop(_ target: DragDropTarget, dragging windowID: WindowSnapshot.ID) -> TileDropPlan? {
        let source = windows[windowID].flatMap { window in isDroppable(window) ? window : nil }
        let guide = windows[target.id].flatMap { window in window.id != windowID && isDroppable(window) && window.matches(target.window) && target.target.map(window.matches) != false ? window : nil }
        return source.flatMap { source in shownWorkspace(for: workspaceKey(for: source)).map { held in (source, held) } }.flatMap { source, held in
            guide.flatMap { guide in
                isProjectedVisible(source, in: held.key, using: held.shown) && held.shown.frames[guide.id] != nil
                    ? tileDrop(target.zone, dragging: source, onto: guide, on: held.shown, in: held.key, from: held.workspace) : nil
            }
        }
    }

    func accepts(_ plan: TileDropPlan) -> Bool {
        let shown = isWorkspaceVisible(plan.workspace) && !plan.display.isRetired ? projection(for: plan.workspace) : nil
        let isEligible =
            current(plan.source).map { source in isDroppable(source) && workspaceKey(for: source) == plan.workspace && isProjectedVisible(source, in: plan.workspace, using: shown) } == true
        return isEligible && current(plan.guide).map(isDroppable) == true && shown?.display == plan.display && shown?.frames[plan.guide.id] == plan.targetFrame
            && layoutWorkspaces[plan.workspace]?.layout == plan.previous
    }

    mutating func drop(_ plan: TileDropPlan) -> [DesktopEffect] {
        accepts(plan)
            ? editLayout(in: plan.workspace, focusing: plan.source.id) { workspace in
                workspace.layout = plan.next
                workspace.nextStripColumn = plan.nextStripColumn
                workspace.stripMotion = nil
            } : []
    }

    private func shownWorkspace(for key: LogicalWorkspaceKey?) -> (key: LogicalWorkspaceKey, workspace: LogicalWorkspace, shown: WorkspaceProjection)? {
        key.flatMap { key in layoutWorkspaces[key].flatMap { workspace in isWorkspaceVisible(key) ? projection(for: key, using: workspace).map { shown in (key, workspace, shown) } : nil } }
    }

    private func isDroppable(_ window: WindowSnapshot) -> Bool { !window.isFullscreen && window.nativeMembershipConfirmed && !isSetAside(window.id) }

    private func tileDrop(
        _ zone: DropZone, dragging source: WindowSnapshot, onto guide: WindowSnapshot, on shown: WorkspaceProjection, in key: LogicalWorkspaceKey, from workspace: LogicalWorkspace
    ) -> TileDropPlan? {
        var next = workspace
        let destination: CGRect?
        switch (shown.tree, shown.strip) {
        case (let tree?, nil):
            next.tiling = workspace.tiling.dropping(zone, dragging: source.id, onto: guide.id)
            let eligible = Set(tree.windowIDs).union([source.id])
            let tiled = next.tiling == workspace.tiling ? nil : next.tiling.tiled(where: eligible.contains)
            destination = tiled?.layout(in: shown.bounds, gap: policy.padding.windowGap, minimumSize: policy.minimumWindowSize).frames[source.id]
        case (nil, let strip?):
            let original = fitted(workspace.strip, to: shown.bounds)
            let columnID = next.allocateColumnID()
            let floated = workspace.tiling.states[source.id] == .floating
            let edited = zone == .centerSwap && floated ? original : original.dropping(zone, dragging: source.id, onto: guide.id, newColumnID: columnID, stackLimit: policy.maximumTileStack)
            next.tiling = floated ? workspace.tiling.togglingFloating(source.id) : workspace.tiling
            next.strip = edited.focusingColumn()
            let eligible = Set(strip.columns.flatMap(\.members)).union([source.id])
            destination = edited == original ? nil : next.strip.retaining(eligible.contains).frames(from: shown.bounds.origin)[source.id]
        case (_, _): return nil
        }
        return destination.flatMap { frame in
            shown.frames[guide.id].map { targetFrame in
                TileDropPlan(
                    workspace: key, source: source, guide: guide, zone: zone, display: shown.display, targetFrame: targetFrame, previewFrame: frame, previous: workspace.layout, next: next.layout,
                    nextStripColumn: next.nextStripColumn)
            }
        }
    }

    // --- [SPLIT_RESIZING]

    func splitResize(for window: WindowSnapshot, using grip: DragGrip, from anchor: CGRect) -> SplitResizePlan? {
        let resize: (edges: Set<Direction>, origin: SplitResizePlan.Position, hit: CGPoint?)? =
            switch grip.kind {
            case .move: nil
            case .resize(let edges) where !grip.isModifierDrag: (edges, .native(anchor), grip.origin)
            case .resize(let edges): (edges, .pointer(grip.origin), edges.isEmpty ? grip.origin : nil)
            }
        return resize.flatMap { resize in shownWorkspace(for: workspaceKey(for: window)).map { held in (resize, held) } }.flatMap { resize, held in
            let reach = (settings.input.eventTap.drag ?? .default).resizeEdgeTolerance
            let dividers = Direction.allCases.filter { edge in resize.edges.isEmpty || resize.edges.contains(edge) }.compactMap { edge in
                held.shown.solution?.divider(at: resize.hit, tolerance: reach, for: window.id, touching: edge, windowFrame: anchor)
            }
            let members = (held.shown.tree?.windowIDs ?? []).filter { id in dividers.contains { divider in divider.edge(for: id) != nil } }
            let participants = Dictionary(members.compactMap { id in windows[id].map { window in (id, window) } }) { first, _ in first }
            return dividers.isEmpty
                ? nil
                : held.shown.frames[window.id].map { frame in
                    SplitResizePlan(workspace: held.key, window: window, participants: participants, original: held.workspace.tiling, dividers: dividers, origin: resize.origin, projectedAnchor: frame)
                }
        }
    }

    mutating func resizeSplit(_ plan: SplitResizePlan, to position: SplitResizePlan.Position, finishing: Bool = false) -> [DesktopEffect] {
        switch (accepts(plan), finishing) {
        case (true, _): editSplit(plan, recording: finishing) { tiling in plan.resizing(tiling, to: position) }
        case (false, true): cancelSplitResize(plan)
        case (false, false): []
        }
    }

    mutating func cancelSplitResize(_ plan: SplitResizePlan) -> [DesktopEffect] { editSplit(plan, plan.restoring) }

    private func accepts(_ plan: SplitResizePlan) -> Bool {
        let window = current(plan.window)
        let isTiled = [.bsp, .dwindle, .containers].contains(layoutMode(for: plan.workspace)) && layoutWorkspaces[plan.workspace]?.tiling.states[plan.window.id] != .floating
        return isTiled && isWorkspaceVisible(plan.workspace) && plan.participants.values.allSatisfy { participant in current(participant) != nil }
            && window.map { window in workspaceKey(for: window) == plan.workspace && window.isVisible && !window.isFullscreen && stash[id: window.id] == nil } == true
    }

    private mutating func editSplit(_ plan: SplitResizePlan, recording: Bool = false, _ edit: (TilingWorkspace<WindowSnapshot.ID>) -> TilingWorkspace<WindowSnapshot.ID>) -> [DesktopEffect] {
        let depth = policy.undoDepth
        return editLayout(in: plan.workspace, includingDragged: plan.nativeAnchor == nil, retainingFrameOf: plan.nativeAnchor, recordingHistory: false) { workspace in
            workspace.tiling = edit(workspace.tiling)
            workspace = recording ? workspace.recording(before: .init(mode: workspace.mode, tiling: plan.restoring(workspace.tiling), strip: workspace.strip), depth: depth) : workspace
        }
    }

    // --- [LAYOUT]

    mutating func setLayoutMode(_ mode: LayoutMode, for key: LogicalWorkspaceKey) -> [DesktopEffect] {
        switch layoutWorkspaces[key] {
        case _ where key.slot < 1 || key.surface.spaceID == 0 || display(uuid: key.surface.displayUUID)?.isUsable != true: return []
        case let current? where current.mode == mode: return []
        case let existing:
            let members = workspaceMembers(key)
            let focused = focusedWindowID.flatMap { id in members.contains { window in window.id == id } ? id : nil }
            let prior = existing ?? LogicalWorkspace(policy: policy)
            let workspace = prior.settled.with { workspace in workspace.mode = mode }.recording(before: prior.layout, depth: policy.undoDepth)
            layoutWorkspaces[key] = workspace
            seed(members, in: key)
            let current = layoutWorkspaces[key] ?? workspace
            let preferred = focused ?? current.focused ?? (mode == .strip ? projection(for: key)?.strip?.activeMember : nil)
            layoutWorkspaces[key] = preferred.map { id in rememberingLayoutFocus(id, in: current, on: key) } ?? current
            let visible = workspaceKey(on: key.surface)
            return visible == key ? reconcile(key) + (focused.flatMap { id in windows[id] }.map { isProjectedVisible($0) } == false ? observeFocus(nil) : []) : []
        }
    }

    mutating func rewindWorkspaceLayout(
        from source: WritableKeyPath<LogicalWorkspace, [LogicalWorkspace.Layout]>, to destination: WritableKeyPath<LogicalWorkspace, [LogicalWorkspace.Layout]>
    ) -> [DesktopEffect] {
        workspaceKey(for: activeSpaceID).flatMap { key in
            layoutWorkspaces[key]?.stepping(from: source, to: destination).map { next in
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
        switch isWorkspaceVisible(key) ? projected ?? projection(for: key) : nil {
        case let shown?:
            let background = windows.values.compactMap { window in
                let home = workspaceKey(for: window)
                return home?.surface == key.surface && home != key && !window.isSticky && !isScratchpad(window.id) && window.isVisible && !window.isFullscreen ? window.id : nil
            }
            let shouldPark = shown.temporarilyParked.union(background)
            let parkedHere = Set(
                managed.lazy.compactMap { id, window in (window.isParked || plannedParking.contains(id)) && window.home?.surface == key.surface && window.scratchpads.isEmpty ? id : nil })
            let revealing = parkedHere.subtracting(shouldPark)
            let unparked = revealing.sorted().compactMap { id in windows[id] }.map { window in DesktopEffect.unparkWindow(window: window, targetSpaceID: key.surface.spaceID) }
            let parked = shouldPark.subtracting(parkedHere).sorted().compactMap { id in windows[id] }.map(parking)
            let dragging = includingDragged ? nil : interactionMode[case: \.dragging]?.windowID
            let transferred = revealing.union(moved)
            let frames = shown.frames.merging(shown.floatingFrames.filter { id, _ in transferred.contains(id) }) { tiled, _ in tiled }
            let writes = commitFrames(frames.filter { id, _ in id != dragging && !restoring.contains(id) }, on: shown.display, history: .skip, reasserting: transferred)
            let selection = member.flatMap { id in explicitly || shown[id] != nil ? id : nil }
            let focused = explicitly || selection != focusedWindowID ? focus(selection) : []
            return unparked + writes + focused + parked
        case nil: return []
        }
    }

    mutating func seed(_ arrivals: [WindowSnapshot], in key: LogicalWorkspaceKey) {
        let workspace = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
        let mode = workspace.mode ?? policy.defaultLayoutMode
        arrivals.filter { window in managed[window.id]?.home == nil }.forEach { window in managed[window.id, default: ManagedWindow()].home = key }
        let candidates = arrivals.filter { window in
            managed[window.id]?.home == key && window.nativeMembershipConfirmed && window.isVisible && !window.isFullscreen && !window.isSticky && !isScratchpad(window.id)
        }
        layoutWorkspaces[key] =
            switch mode {
            case .float: workspace
            case .bsp, .dwindle, .containers: workspace.with { edited in edited.tiling = tiling(workspace, adding: candidates, as: mode, in: key) }
            case .strip: columns(of: workspace, adding: candidates, in: key)
            }
    }

    private mutating func editLayout(
        in key: LogicalWorkspaceKey, focusing member: WindowSnapshot.ID? = nil, includingDragged: Bool = false, retainingFrameOf retained: WindowSnapshot.ID? = nil, recordingHistory: Bool = true,
        _ edit: (inout LogicalWorkspace) -> Void
    ) -> [DesktopEffect] {
        let previous = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
        let edited = previous.with(edit)
        let next = edited.strip.columns != previous.strip.columns || edited.tiling.states != previous.tiling.states ? edited.settled : edited
        let focused = member.map { id in rememberingLayoutFocus(id, in: next, on: key) } ?? next
        let changed = focused != previous
        layoutWorkspaces[key] = changed ? (recordingHistory ? focused.recording(before: previous.layout, depth: policy.undoDepth) : focused) : layoutWorkspaces[key]
        let retainedFrames = Set([retained].compactMap(\.self))
        return changed || member.map({ id in focusedWindowID != id }) == true ? reconcile(key, focusing: member, includingDragged: includingDragged, retainingFramesOf: retainedFrames) : []
    }

    private func tiling(_ workspace: LogicalWorkspace, adding candidates: [WindowSnapshot], as mode: LayoutMode, in key: LogicalWorkspaceKey) -> TilingWorkspace<WindowSnapshot.ID> {
        let known = Set(workspace.tiling.root?.windowIDs ?? [])
        let arriving = candidates.filter { window in !known.contains(window.id) }
        let shown = arriving.isEmpty ? nil : projection(for: key)
        let focused = workspace.focused.flatMap { id in shown?.tree?.contains(id) == true ? id : nil }
        let visible = shown?.tree?.windowIDs ?? []
        let members = Set(visible).union(arriving.lazy.map(\.id))
        return arriving.reduce((workspace.tiling, visible.last)) { state, window in
            let anchor = focused ?? state.1
            let tiles = {
                window.id == arriving.first?.id
                    ? shown?.solution?.frames
                    : shown.flatMap { shown in state.0.tiled(where: members.contains)?.layout(in: shown.bounds, gap: policy.padding.windowGap, minimumSize: policy.minimumWindowSize).frames }
            }
            let axis = LayoutAxis(splitting: mode == .dwindle ? window.frame : anchor.flatMap { id in tiles()?[id] } ?? shown?.bounds ?? window.frame)
            let next = state.0.inserting(window.id, beside: anchor, axis: axis)
            let tiling: TilingWorkspace<WindowSnapshot.ID> =
                switch (mode, next.root) {
                case (.containers, .container(let container)?) where container.arrangement.style != nil: next
                case (.containers, _): next.settingContainerStyle(.tiles)
                case (_, _): next
                }
            return (tiling, tiling.states[window.id] == .floating ? anchor : window.id)
        }.0
    }

    private func columns(of workspace: LogicalWorkspace, adding candidates: [WindowSnapshot], in key: LogicalWorkspaceKey) -> LogicalWorkspace {
        let existing = Set(workspace.strip.columns.flatMap(\.members))
        let fresh = candidates.filter { window in !existing.contains(window.id) }
        return workspace.with { edited in
            edited.strip = display(uuid: key.surface.displayUUID).map { display in fitted(workspace.strip, to: display.paddedBounds(using: policy.padding)) } ?? workspace.strip
            fresh.forEach { window in
                let columnID = edited.allocateColumnID()
                edited.strip = edited.strip.insertingColumn(StripColumn(members: [window.id], id: columnID))
            }
            edited.strip = fresh.isEmpty ? edited.strip : edited.strip.focusingColumn()
            edited.stripMotion = workspace.strip == edited.strip ? edited.stripMotion : nil
        }
    }

    // --- [STRIP_CAMERA]

    mutating func settleHiddenMotions() {
        let hidden = layoutWorkspaces.compactMap { key, workspace in
            workspace.stripMotion.flatMap { motion in isWorkspaceVisible(key) && display(id: motion.display.id) == motion.display && !motion.display.isRetired ? nil : key }
        }
        hidden.forEach { key in layoutWorkspaces[key]?.stripMotion = nil }
    }

    mutating func beginStripSwipe(_ gesture: TrackpadGestureEvent, from origin: TrackpadGestureEvent.Origin) {
        let held = shownWorkspace(for: origin.surface.map(workspaceKey(on:)))
        switch (gesture.kind, held, held?.shown.strip, held?.shown.stripGeometry) {
        case (.swipe(let direction, _), let (key, workspace, shown)?, let strip?, let geometry?)
        where strip.activeColumn != nil && direction.axis == strip.axis && shown.display == origin.display && !shown.display.isRetired:
            let camera = fitted(workspace.strip, to: shown.bounds)
            let launch = gesture.velocity.map { velocity in StripSwipeState.Launch(velocity: camera.project(velocity.vector), at: velocity.measuredAt) }
            layoutWorkspaces[key] = workspace.settled.with { workspace in workspace.strip = camera }
            interactionMode = .swiping(
                StripSwipeState(
                    workspace: key, display: shown.display, initial: camera, viewport: camera.viewport, originCentroid: gesture.centroid, geometry: geometry,
                    tracker: VelocityEstimator(policy.stripDynamics.velocity).recording(.zero, at: gesture.timestamp), opening: launch))
        default: break
        }
    }

    mutating func steerStrip(_ swipe: StripSwipeState, with gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        let retained = layoutWorkspaces[swipe.workspace]?.strip
        let valid = retained.map(swipe.owns) == true && display(id: swipe.display.id) == swipe.display && !swipe.display.isRetired && isWorkspaceVisible(swipe.workspace)
        let shown = valid ? projection(for: swipe.workspace) : nil
        switch (shown, shown?.strip, shown?.stripGeometry) {
        case (let shown?, let strip?, let geometry?) where strip.activeColumn != nil:
            let travel = strip.project(CGVector(dx: gesture.centroid.x - swipe.originCentroid.x, dy: gesture.centroid.y - swipe.originCentroid.y))
            let camera = camera(of: swipe, travelling: travel, over: strip, on: geometry)
            switch gesture.transition {
            case .changed:
                interactionMode = .swiping(
                    swipe.with { swipe in
                        (swipe.geometry, swipe.opening, swipe.viewport) = (geometry, nil, camera.stored)
                        swipe.tracker = swipe.tracker.recording(CGPoint(x: travel, y: 0), at: gesture.timestamp)
                    })
                return editLayout(in: swipe.workspace, recordingHistory: false) { workspace in workspace.strip = workspace.strip.scrolling(to: camera.stored) }
            case .ended(let end):
                let velocity = end == .lifted ? swipe.velocity(releasedAt: travel, time: gesture.timestamp, within: policy.stripDynamics.velocity.span) : 0
                interactionMode = .idle
                return moveStrip(
                    in: swipe.workspace, over: shown, to: strip.scrolling(to: camera.shown).settling(velocity: velocity, dynamics: policy.stripDynamics), focusing: true, from: camera.stored)
            case .began, .cancelled: return cancelStripSwipe()
            }
        default: return cancelStripSwipe()
        }
    }

    mutating func cancelStripSwipe() -> [DesktopEffect] {
        interactionMode[case: \.swiping].map { swipe in
            interactionMode = .idle
            let restores = layoutWorkspaces[swipe.workspace].map { swipe.owns($0.strip) } == true
            return restores ? editLayout(in: swipe.workspace, recordingHistory: false) { workspace in workspace.strip = swipe.initial } : []
        } ?? []
    }

    mutating func centerStripColumn(_ columnID: UUID, in key: LogicalWorkspaceKey) -> [DesktopEffect] {
        projection(for: key).map { shown in
            let target = shown.strip.flatMap { strip in strip.columns.index(id: columnID).map { index in strip.focusingColumn(index, alignment: .center) } }
            return moveStrip(in: key, over: shown, to: target, focusing: true)
        } ?? []
    }

    mutating func advanceStripMotion(for key: LogicalWorkspaceKey, expected: StripMotion, elapsed: Double) -> [DesktopEffect] {
        let active = layoutWorkspaces[key].flatMap { workspace in workspace.stripMotion.map { motion in (workspace, motion) } }
        switch active {
        case (let current, let motion)? where motion.revision == expected.revision && motion.display.isRetired:
            layoutWorkspaces[key] = current.settled
            return []
        case (let current, let motion)? where motion.revision == expected.revision && isWorkspaceVisible(key) && elapsed.isFinite && elapsed >= 0 && elapsed > (motion.elapsed ?? -.infinity):
            let ongoing = motion.duration.isFinite && elapsed < motion.duration
            let moved = current.with { workspace in
                workspace.strip = current.strip.scrolling(to: ongoing ? motion.viewport(at: elapsed) : motion.to)
                workspace.stripMotion?.elapsed = elapsed
            }
            let shown = projection(for: key, using: moved)
            let isValid =
                shown?.display == motion.display && shown?.stripGeometry == motion.geometry && shown?.strip?.columns.index(id: motion.targetColumn) != nil
                && moved.strip.columns.index(id: motion.targetColumn) == motion.to.activeColumnIndex
            switch (isValid, ongoing) {
            case (true, true):
                layoutWorkspaces[key] = moved
                return moved.strip.viewport == current.strip.viewport ? [] : reconcile(key, using: shown)
            case (true, false):
                let member = motion.focusAtEnd.flatMap(self.current)?.id
                layoutWorkspaces[key] = moved.settled.with { workspace in
                    workspace.focused = member ?? workspace.focused
                    workspace.tiling = member.map(workspace.tiling.focusing) ?? workspace.tiling
                }
                return reconcile(key, focusing: member, using: shown)
            case (false, _):
                layoutWorkspaces[key] = current.settled
                return []
            }
        default: return []
        }
    }

    private func camera(
        of swipe: StripSwipeState, travelling travel: Double, over strip: StripWorkspace<WindowSnapshot.ID>, on geometry: StripWorkspace<WindowSnapshot.ID>.Geometry
    ) -> (shown: StripViewport, stored: StripViewport) {
        let shift = swipe.viewport.offset - strip.viewport.offset
        let offset = policy.stripDynamics.rubberBand.clampedOffset(
            swipe.initial.viewport.offset - shift + travel, within: 0...max(0, geometry.tracks.last?.start ?? 0), dimension: strip.viewportLength)
        return (StripViewport(activeColumnIndex: strip.viewport.activeColumnIndex, offset: offset), StripViewport(activeColumnIndex: swipe.viewport.activeColumnIndex, offset: offset + shift))
    }

    private mutating func moveStrip(
        in key: LogicalWorkspaceKey, over shown: WorkspaceProjection, to projected: StripWorkspace<WindowSnapshot.ID>?, focusing: Bool, from release: StripViewport? = nil
    ) -> [DesktopEffect] {
        let dynamics = policy.stripDynamics
        let stored = layoutWorkspaces[key].map { workspace in fitted(workspace.strip, to: shown.bounds) }.map { strip in release.map(strip.scrolling(to:)) ?? strip }
        switch (layoutWorkspaces[key], stored, projected.flatMap { projected in stored?.following(projected)?.viewport }, projected?.activeColumn?.id, shown.stripGeometry) {
        case (let workspace?, let stored?, let target?, let columnID?, let geometry?):
            let duration = dynamics.settlingDuration(from: stored.viewport.offset, to: target.offset, velocity: target.velocity).clamped(fallback: 0)
            let next = StripMotion(
                revision: workspace.motionRevision + 1, display: shown.display, from: stored.viewport, to: StripViewport(activeColumnIndex: target.activeColumnIndex, offset: target.offset),
                initialVelocity: target.velocity, dynamics: dynamics, duration: duration, targetColumn: columnID, geometry: geometry,
                focusAtEnd: focusing ? projected?.activeMember.flatMap { id in windows[id] } : nil)
            layoutWorkspaces[key] = workspace.with { workspace in (workspace.strip, workspace.motionRevision, workspace.stripMotion) = (stored, next.revision, next) }
            return duration > 0 ? [] : advanceStripMotion(for: key, expected: next, elapsed: duration)
        default: return []
        }
    }
}
