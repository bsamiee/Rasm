internal import CasePaths
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Pointer
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct DragSession: Editable, Equatable, Sendable {
    enum Position: Equatable, Sendable {
        case pointer(CGPoint)
        case native(CGRect)
    }

    @CasePathable @dynamicMemberLookup fileprivate enum Geometry: Equatable, Sendable {
        case nativeMove
        case move(CGRect)
        case resize(CooperativeResize<WindowSnapshot.ID>, edges: Set<Direction>)
        case split(SplitResizePlan)
    }

    @CasePathable @dynamicMemberLookup enum Target: Equatable, Sendable {
        case edgeHidden(WindowSnapshot.ID)
        case tile(TileDropPlan, guide: DragDropTarget)
        case zone(ZonePreview.Selection, frame: CGRect)
        case place(WindowPlacement, across: [ZonePreview.Selection], on: Display)
    }

    let source: DragSource
    let window: WindowSnapshot
    let departures: [WindowSnapshot.ID: CGRect]
    let sourceDisplay: Display?
    let originalOpacity: Float?
    fileprivate var geometry: Geometry
    var cursor: CGPoint
    var target: Target?
    fileprivate var constraints: [WindowSnapshot.ID: [LayoutAxis: ClosedRange<CGFloat>]] = [:]

    var windowID: WindowSnapshot.ID { window.id }
    var split: SplitResizePlan? { geometry.split }
    fileprivate var followsNativeResize: Bool { !source.isModifierDrag && source.kind != .move }
    fileprivate var history: FrameHistoryPolicy { .recordFrom(departures, on: sourceDisplay) }

    fileprivate func accepts(_ next: DragSource) -> Bool {
        let isUntimed = source.beganAt == nil && source.creationRank == nil && next.beganAt == nil && next.creationRank == nil
        return source == next || isUntimed && (source.window, source.kind, source.isModifierDrag) == (next.window, next.kind, next.isModifierDrag)
    }

    // --- [TARGETS]

    fileprivate func retargeted(to event: DragHoverEvent, in state: DesktopState) -> Self {
        let resolved = source.kind == .move ? resolve(event, in: state) : nil
        return with { session in
            session.cursor = event.cursor
            session.target = event.phase == .ended && !source.isModifierDrag && resolved != target ? nil : resolved
        }
    }

    private func resolve(_ event: DragHoverEvent, in state: DesktopState) -> Target? {
        let edgeHidden = state.edgeHiddenWindow(at: event.cursor).flatMap { id in id == windowID ? nil : id }
        let tile: () -> Target? = {
            event.dropTarget.flatMap { guide -> Target? in
                let held = target?.tile.flatMap { plan, current in current == guide && event.phase == .changed && state.accepts(plan) ? plan : nil }
                return (held ?? state.tileDrop(guide, dragging: windowID)).map { plan in .tile(plan, guide: guide) }
            }
        }
        let zone: () -> Target? = { event.zonePreview.flatMap { preview in zoned(preview, in: state) } }
        let edge: () -> Target? = {
            event.snapPreview.flatMap { snap in
                state.display(id: snap.displayID).flatMap { display in !display.isRetired && (event.snapDisplay ?? display) == display ? display : nil }.flatMap { display in
                    state.windows[windowID].flatMap { window in state.placement(of: .region(rect: snap.region), for: window, on: display) }.map { placement in
                        Target.place(placement, across: [], on: display)
                    }
                }
            }
        }
        let (first, second) = event.multiZoneSpanningRequested ? (zone, tile) : (tile, zone)
        return edgeHidden.map(Target.edgeHidden) ?? first() ?? second() ?? edge()
    }

    private func zoned(_ preview: ZonePreview, in state: DesktopState) -> Target? {
        switch preview.selections.first {
        case _ where !preview.selections.allSatisfy(state.accepts): nil
        case let selection? where preview.selections.allSatisfy({ $0.surface == selection.surface }): .zone(selection, frame: preview.frame)
        case .some:
            state.displays.display(holding: preview.frame).map { display in
                .place(WindowPlacement(frame: preview.frame, bounds: display.bounds.union(preview.frame)), across: preview.selections, on: display)
            }
        case nil: nil
        }
    }

    func preview(in state: DesktopState) -> ZonePreviewSnapshot? {
        var window: WindowSnapshot? { state.windows[windowID]?.with { window in window.frame = geometry.move ?? window.frame } }
        let snapshot: ZonePreviewSnapshot? =
            switch target {
            case .zone(let zone, _):
                ZonePreviewSnapshot(
                    on: zone.display, zoneRects: zone.zones.rects, activeIndices: Set(zone.indices), spannedIndices: zone.indices.count > 1 ? Set(zone.indices) : [], window: window, isSnapping: true)
            case .place(let placement, let selections, let display): ZonePreviewSnapshot(of: placement.frame, spanning: selections.count > 1, on: display, among: state.displays, window: window)
            case .tile(let plan, let guide):
                ZonePreviewSnapshot(on: plan.display, zoneRects: [plan.previewFrame], activeIndices: [0], window: window, isSnapping: true).with { snapshot in snapshot.guide = guide }
            case .edgeHidden, nil: nil
            }
        return snapshot?.with { snapshot in snapshot.cursor = cursor }
    }

    // --- [GEOMETRY]

    func observing(frame: CGRect?, previous: CGRect?, insteadOf requested: CGRect, for id: WindowSnapshot.ID, tolerance: CGSize) -> Self {
        switch (geometry, frame) {
        case (.move(requested), _) where id == windowID && cursor == source.origin: return with { $0.geometry = .move(frame ?? previous ?? requested) }
        case (.resize, let actual?) where departures[id] != nil:
            let prior = constraints[id] ?? [:]
            let learned = LayoutAxis.allCases.compactMap { axis -> (LayoutAxis, ClosedRange<CGFloat>)? in
                let (achieved, proposed) = (actual.size[keyPath: axis.length], requested.size[keyPath: axis.length])
                let tolerance = tolerance[keyPath: axis.length]
                let tested = previous.map { abs($0.size[keyPath: axis.length] - proposed) > tolerance } == true
                let range = prior[axis] ?? 0 ... .infinity
                let excess = tested ? achieved - proposed : 0
                let least = range.lowerBound <= achieved ? range.lowerBound : 0
                let most = range.upperBound >= achieved ? range.upperBound : .infinity
                return excess > tolerance ? (axis, achieved...most) : excess < -tolerance ? (axis, least...achieved) : nil
            }
            return with { $0.constraints[id] = prior.merging(learned) { _, current in current } }
        case (.nativeMove, _), (.move, _), (.resize, _), (.split, _): return self
        }
    }

    fileprivate func frames(_ resize: CooperativeResize<WindowSnapshot.ID>, moving edges: Set<Direction>, to position: Position, in bounds: CGRect, minimum base: CGSize) -> [WindowSnapshot.ID: CGRect]
    {
        func limits(_ id: WindowSnapshot.ID) -> (minimum: CGSize, maximum: CGSize?) {
            constraints[id].map { axes -> (CGSize, CGSize?) in
                let width = axes[.horizontal] ?? 0 ... .infinity
                let height = axes[.vertical] ?? 0 ... .infinity
                let minimum = CGSize(width: min(max(base.width, width.lowerBound), width.upperBound), height: min(max(base.height, height.lowerBound), height.upperBound))
                return (minimum, CGSize(width: width.upperBound, height: height.upperBound))
            } ?? (base, nil)
        }
        let origin = departures[windowID]
        let anchor = limits(windowID)
        let proposed: CGRect? =
            switch position {
            case .native(let frame): frame
            case .pointer(let cursor): WindowPlacement(.resize(edges: edges, delta: source.travel(to: cursor)), in: bounds, current: origin, minimumSize: anchor.minimum)?.frame
            }
        return proposed.map { frame in followsNativeResize && frame == origin ? departures : resize.frames(to: frame, in: bounds, moving: edges) { $0 == windowID ? anchor : limits($0) } } ?? [:]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [LIFECYCLE]

    mutating func dragHover(_ event: DragHoverEvent) -> [DesktopEffect] {
        let source = event.source
        let window = windows[source.windowID]
        let sameWindow = event.nativeResize.map { source.window.sameOwner(as: $0) && window?.matches($0) == true && $0.bounds.isFiniteNonEmpty } ?? true
        return switch (event.phase, window, interactionMode) {
        case (.began, let window?, _) where sameWindow && source.matches(window) && isProjectedVisible(window) && !isHiddenByWorkspace(window.id):
            [source.window.bounds, event.nativeResize?.bounds ?? window.frame].first(where: \.isFiniteNonEmpty).map { beginDrag(event, for: window, from: $0) } ?? []
        case (let phase, let window?, .dragging(let session)) where window.isSameOccupant(as: session.window) && session.accepts(source):
            switch phase {
            case .began: []
            case .changed: updateDrag(session, to: event)
            case .ended where sameWindow: commitDrag(session, at: event, for: window)
            case .ended, .cancelled: cancelDrag(session)
            }
        case (_, _, _): []
        }
    }

    private mutating func beginDrag(_ event: DragHoverEvent, for window: WindowSnapshot, from anchor: CGRect) -> [DesktopEffect] {
        let teardown = exitInteractionMode()
        let source = event.source
        let screen = display(for: window)
        let restoring: [DesktopEffect]
        let geometry: DragSession.Geometry
        let departures: [WindowSnapshot.ID: CGRect]
        switch source.kind {
        case .move:
            let restored =
                policy.restoreWindowFrameOnDrag
                ? screen.flatMap { display in
                    managed[window.id]?.history?.initialFrame(in: display.usableBounds).map { frame in
                        let fraction = (source.origin.clamped(to: anchor).x - anchor.minX) / anchor.width
                        let target = CGRect(
                            x: source.origin.x - frame.width * fraction, y: source.origin.y - min(max(0, source.origin.y - anchor.minY), frame.height), width: frame.width, height: frame.height)
                        return (placement: WindowPlacement(frame: target, bounds: display.bounds.union(target), alignment: CGPoint(x: fraction, y: 0)), display: display)
                    }
                } : nil
            restoring = restored.map { place(window.id, at: $0.placement, on: $0.display, history: .skip) } ?? []
            geometry = source.isModifierDrag ? .move(restored?.placement.frame ?? anchor) : .nativeMove
            departures = [window.id: anchor]
        case .resize(let edges):
            restoring = []
            let home = workspaceKey(for: window)
            let shown = home.flatMap { projection(for: $0) }
            switch splitResize(source, from: anchor, touching: edges, in: home, over: shown) {
            case let plan?:
                geometry = .split(plan)
                departures = [:]
            case nil:
                let neighbors = windows.filter { id, neighbor in
                    neighbor.spaceID == window.spaceID && neighbor.displayID == window.displayID && neighbor.isVisible && !neighbor.isFullscreen && !isSetAside(id) && shown?.hides(id) != true
                        && neighbor.nativeMembershipConfirmed && (neighbor.isSticky || workspaceKey(for: neighbor) == home)
                }.mapValues(\.frame)
                let resize = CooperativeResize(of: window.id, among: neighbors.merging([window.id: anchor]) { _, held in held }, tolerance: policy.cooperativeResizeTolerance)
                departures = resize.originalFrames
                geometry = .resize(resize, edges: edges)
            }
        }
        let original = policy.makeDraggedWindowTransparent && window.opacity != policy.dragOpacity ? window.opacity : nil
        let session = DragSession(source: source, window: window, departures: departures, sourceDisplay: screen, originalOpacity: original, geometry: geometry, cursor: event.cursor, target: nil)
            .retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        let initial = followNativeResize(of: window, after: anchor)
        return teardown + restoring + (original == nil ? [] : [window.settingAlpha(policy.dragOpacity)]) + initial + revealAtEdge(from: nil, to: session.target?.edgeHidden)
    }

    private mutating func updateDrag(_ current: DragSession, to event: DragHoverEvent) -> [DesktopEffect] {
        let moving = current.source.isModifierDrag ? follow(current, to: .pointer(event.cursor)) : []
        let session = current.retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        return moving + revealAtEdge(from: current.target?.edgeHidden, to: session.target?.edgeHidden)
    }

    private mutating func releaseDrag(_ session: DragSession, revealing next: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        interactionMode = .idle
        let reveal = revealAtEdge(from: session.target?.edgeHidden, to: next)
        let restored = session.originalOpacity.flatMap { alpha in
            windows[session.windowID].flatMap { window in window.isSameOccupant(as: session.window) ? window.with { window in window.opacity = alpha } : nil }
        }
        windows[session.windowID] = restored ?? windows[session.windowID]
        return (restored.map { window in [window.settingAlpha(window.opacity)] } ?? []) + reveal
    }

    private mutating func commitDrag(_ current: DragSession, at event: DragHoverEvent, for window: WindowSnapshot) -> [DesktopEffect] {
        let session = current.retargeted(to: event, in: self)
        let released = releaseDrag(current, revealing: session.target?.edgeHidden)
        switch session.target {
        case .edgeHidden(let id): return released + revealAtEdge([(id, .revealed)]) + focus(id)
        case .tile(let plan, _): return released + drop(plan)
        case .zone(let selection, let frame): return released + snap(window, into: (selection, frame), history: session.history)
        case .place(let placement, _, let display): return released + place(window.id, at: placement, on: display, history: session.history)
        case nil where session.followsNativeResize:
            let frame = event.nativeResize?.bounds ?? window.frame
            windows[window.id]?.frame = frame
            saveFrameHistory(frame, after: session.departures[window.id], for: window, on: session.sourceDisplay)
            return released + follow(session, to: .native(frame), finishing: true)
        case nil where !session.source.isModifierDrag:
            saveFrameHistory(window.frame, after: session.departures[window.id], for: window, on: session.sourceDisplay)
            return released
        case nil: return released + follow(session, to: .pointer(event.cursor), finishing: true)
        }
    }

    mutating func cancelDrag(_ session: DragSession) -> [DesktopEffect] {
        let released = releaseDrag(session)
        switch session.geometry {
        case .split(let plan) where session.followsNativeResize: return released + (windows[session.windowID].map { window in resizeSplit(plan, to: .native(window.frame), finishing: true) } ?? [])
        case .split(let plan): return released + cancelSplitResize(plan)
        case .nativeMove, .move, .resize:
            Set(session.constraints.keys).union([session.windowID]).sorted().compactMap { windows[$0] }.forEach { window in
                saveFrameHistory(window.frame, after: session.departures[window.id], for: window, on: session.sourceDisplay)
            }
            return released
        }
    }

    mutating func retireInteraction(involving id: WindowSnapshot.ID) -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session) where session.windowID == id || session.departures[id] != nil || session.split?.participants[id] != nil:
            let plan = session.source.isModifierDrag ? session.split : nil
            let restored = plan.flatMap { plan in
                layoutWorkspaces[plan.workspace].map { workspace in [plan.workspace: workspace.with { workspace in workspace.tiling = plan.restoring(workspace.tiling) }] }
            }
            layoutWorkspaces.merge(restored ?? [:]) { _, latest in latest }
            return releaseDrag(session)
        case .dragging(let session) where session.target?.edgeHidden == id || session.target?.tile?.0.guide.id == id:
            interactionMode = .dragging(session.with { $0.target = nil })
            return []
        case .radial(let session) where session.target?.id == id: return exitInteractionMode()
        case .idle, .radial, .dragging, .switcher, .zoneEditing, .capturingWorkspace, .swiping: return []
        }
    }

    private mutating func revealAtEdge(from previous: WindowSnapshot.ID?, to next: WindowSnapshot.ID?) -> [DesktopEffect] {
        revealAtEdge(previous == next ? [] : [previous.map { id in (id, EdgeReveal.hidden) }, next.map { id in (id, EdgeReveal.revealed) }].compactMap(\.self))
    }

    // --- [GEOMETRY]

    mutating func followNativeResize(of window: WindowSnapshot, after previous: CGRect) -> [DesktopEffect] {
        let resizing = interactionMode[case: \.dragging].flatMap { session in
            let isResized = previous.size != window.frame.size || session.split != nil && previous != window.frame
            return isResized && session.followsNativeResize && window.isSameOccupant(as: session.window) ? session : nil
        }
        return resizing.map { session in follow(session, to: .native(window.frame)) } ?? []
    }

    private mutating func follow(_ session: DragSession, to position: DragSession.Position, finishing: Bool = false) -> [DesktopEffect] {
        let id = session.windowID
        let history: FrameHistoryPolicy = finishing ? session.history : .skip
        switch (session.geometry, position) {
        case (.split(let plan), _): return resizeSplit(plan, to: position, finishing: finishing)
        case (.move(let origin), .pointer(let cursor)):
            let delta = session.source.travel(to: cursor)
            let frame = origin.offsetBy(dx: delta.dx, dy: delta.dy)
            let home = windows[id].flatMap { display(for: $0) }
            return (displays.display(holding: frame, preferring: home?.id) ?? home).map { display in
                frame == origin && windows[id]?.frame == origin ? [] : place(id, at: WindowPlacement(frame: frame, bounds: display.bounds.union(frame)), on: display, history: history)
            } ?? []
        case (.resize(let resize, let edges), _):
            let screen = session.sourceDisplay.flatMap { display(id: $0.id) } ?? windows[id].flatMap { display(for: $0) }
            return screen.map { screen in
                let bounds = screen.paddedBounds(using: policy.padding)
                let native = session.followsNativeResize
                let frames = session.frames(resize, moving: edges, to: position, in: bounds, minimum: policy.minimumWindowSize)
                let changed = frames.filter { member, frame in
                    (member != id || !native) && (frame != session.departures[member] || (member == id || session.constraints[member] != nil) && windows[member]?.frame != frame)
                }
                return commitFrames(changed, on: screen, history: history) { member, frame in session.departures[member].map { WindowPlacement(frame: frame, bounds: bounds, preservingEdgesOf: $0) } }
            } ?? []
        case (.nativeMove, _), (.move, .native): return []
        }
    }
}
