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
        case resize(CooperativeResize<WindowSnapshot.ID>)
        case split(SplitResizePlan)
    }

    @CasePathable @dynamicMemberLookup enum Target: Equatable, Sendable {
        case stash(WindowSnapshot.ID)
        case tile(TileDropPlan, guide: DragDropTarget)
        case zone(ZonePreview.Selection, frame: CGRect)
        case place(WindowPlacement, across: [ZonePreview.Selection], on: Display)
    }

    let grip: DragGrip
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
    fileprivate var followsNativeResize: Bool { !grip.isModifierDrag && grip.kind != .move }
    fileprivate var history: FrameHistoryPolicy { .recordFrom(departures, on: sourceDisplay) }

    fileprivate func accepts(_ next: DragGrip) -> Bool {
        let isUntimed = grip.beganAt == nil && grip.creationRank == nil && next.beganAt == nil && next.creationRank == nil
        return grip == next || isUntimed && (grip.window, grip.kind, grip.isModifierDrag) == (next.window, next.kind, next.isModifierDrag)
    }

    // --- [TARGETS]

    fileprivate func retargeted(to event: DragHoverEvent, in state: DesktopState) -> Self {
        let resolved = grip.kind == .move ? resolve(event, in: state) : nil
        return with { session in
            session.cursor = event.cursor
            session.target = event.phase == .ended && !grip.isModifierDrag && resolved != target ? nil : resolved
        }
    }

    private func resolve(_ event: DragHoverEvent, in state: DesktopState) -> Target? {
        let stashed = state.stashedWindow(at: event.cursor).flatMap { id in id == windowID ? nil : id }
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
        return stashed.map(Target.stash) ?? first() ?? second() ?? edge()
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
            case .stash, nil: nil
            }
        return snapshot?.with { snapshot in snapshot.cursor = cursor }
    }

    // --- [GEOMETRY]

    func observing(frame: CGRect?, previous: CGRect?, insteadOf requested: CGRect, for id: WindowSnapshot.ID, tolerance: CGFloat) -> Self {
        switch (geometry, frame) {
        case (.move(requested), _) where id == windowID && cursor == grip.origin: return with { $0.geometry = .move(frame ?? previous ?? requested) }
        case (.resize, let actual?) where departures[id] != nil:
            let prior = constraints[id] ?? [:]
            let learned = LayoutAxis.allCases.compactMap { axis -> (LayoutAxis, ClosedRange<CGFloat>)? in
                let (achieved, proposed) = (actual.size[keyPath: axis.length], requested.size[keyPath: axis.length])
                let tested = previous.map { abs($0.size[keyPath: axis.length] - proposed) > tolerance } == true
                let range = prior[axis] ?? 0 ... .infinity
                return switch achieved - proposed {
                case let excess where tested && excess > tolerance: (axis, achieved...(range.upperBound >= achieved ? range.upperBound : .infinity))
                case let deficit where tested && deficit < -tolerance: (axis, (range.lowerBound <= achieved ? range.lowerBound : 0)...achieved)
                default: nil
                }
            }
            return with { $0.constraints[id] = prior.merging(learned) { _, current in current } }
        default: return self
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
            case .pointer(let cursor): WindowPlacement(.resize(edges: edges, delta: grip.travel(to: cursor)), in: bounds, current: origin, minimumSize: anchor.minimum)?.frame
            }
        return proposed.map { frame in followsNativeResize && frame == origin ? departures : resize.frames(to: frame, in: bounds, moving: edges) { $0 == windowID ? anchor : limits($0) } } ?? [:]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [LIFECYCLE]

    mutating func dragHover(_ event: DragHoverEvent) -> [DesktopEffect] {
        let grip = event.grip
        let window = windows[grip.windowID]
        let sameWindow = event.nativeResize.map { grip.window.sameOwner(as: $0) && window?.matches($0) == true && $0.bounds.isFiniteNonEmpty } ?? true
        return switch (event.phase, window, interactionMode) {
        case (.began, let window?, _) where sameWindow && grip.matches(window) && isProjectedVisible(window) && !isParked(window.id):
            [grip.window.bounds, event.nativeResize?.bounds ?? window.frame].first(where: \.isFiniteNonEmpty).map { beginDrag(event, for: window, from: $0) } ?? []
        case (let phase, let window?, .dragging(let session)) where window.isSameOccupant(as: session.window) && session.accepts(grip):
            switch phase {
            case .began: []
            case .changed: updateDrag(session, to: event)
            case .ended where sameWindow: commitDrag(session, at: event, for: window)
            case .ended, .cancelled: cancelDrag(session)
            }
        default: []
        }
    }

    private mutating func beginDrag(_ event: DragHoverEvent, for window: WindowSnapshot, from anchor: CGRect) -> [DesktopEffect] {
        let teardown = exitInteractionMode()
        let grip = event.grip
        let source = display(for: window)
        let restoring: [DesktopEffect]
        let geometry: DragSession.Geometry
        let departures: [WindowSnapshot.ID: CGRect]
        switch grip.kind {
        case .move:
            let restored =
                policy.restoreWindowFrameOnDrag
                ? source.flatMap { display in
                    managed[window.id]?.history?.initialFrame(in: display.usableBounds).map { frame in
                        let fraction = (grip.origin.clamped(to: anchor).x - anchor.minX) / anchor.width
                        let target = CGRect(
                            x: grip.origin.x - frame.width * fraction, y: grip.origin.y - min(max(0, grip.origin.y - anchor.minY), frame.height), width: frame.width, height: frame.height)
                        return (placement: WindowPlacement(frame: target, bounds: display.bounds.union(target), alignment: CGPoint(x: fraction, y: 0)), display: display)
                    }
                } : nil
            restoring = restored.map { place(window.id, at: $0.placement, on: $0.display, history: .skip) } ?? []
            geometry = grip.isModifierDrag ? .move(restored?.placement.frame ?? anchor) : .nativeMove
            departures = [window.id: anchor]
        case .resize(let edges):
            restoring = []
            let home = workspaceKey(for: window)
            let shown = home.flatMap { projection(for: $0) }
            switch splitResize(grip, from: anchor, touching: edges, in: home, over: shown) {
            case let plan?:
                geometry = .split(plan)
                departures = [:]
            case nil:
                let candidates = windows.compactMapKeyedValues { id, neighbor in
                    switch id {
                    case window.id: anchor
                    case _
                    where neighbor.spaceID == window.spaceID && neighbor.displayID == window.displayID && neighbor.isVisible && !neighbor.isFullscreen && !isSetAside(id) && shown?.hides(id) != true
                        && neighbor.nativeMembershipConfirmed && (neighbor.isSticky || workspaceKey(for: neighbor) == home):
                        neighbor.frame
                    default: nil
                    }
                }
                let resize = CooperativeResize(of: window.id, among: candidates, tolerance: policy.cooperativeResizeTolerance)
                departures = resize.originalFrames
                geometry = .resize(resize)
            }
        }
        let fade: (original: Float?, effects: [DesktopEffect]) =
            switch window.opacity {
            case let alpha where policy.makeDraggedWindowTransparent && alpha != policy.dragOpacity: (alpha, [window.settingAlpha(policy.dragOpacity)])
            default: (nil, [])
            }
        let session = DragSession(grip: grip, window: window, departures: departures, sourceDisplay: source, originalOpacity: fade.original, geometry: geometry, cursor: event.cursor, target: nil)
            .retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        let initial = followNativeResize(of: window, after: anchor)
        return teardown + restoring + fade.effects + initial + revealStash(from: nil, to: session.target?.stash)
    }

    private mutating func updateDrag(_ current: DragSession, to event: DragHoverEvent) -> [DesktopEffect] {
        let moving = current.grip.isModifierDrag ? follow(current, to: .pointer(event.cursor)) : []
        let session = current.retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        return moving + revealStash(from: current.target?.stash, to: session.target?.stash)
    }

    private mutating func releaseDrag(_ session: DragSession, revealing next: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        interactionMode = .idle
        let reveal = revealStash(from: session.target?.stash, to: next)
        switch (session.originalOpacity, windows[session.windowID]) {
        case (let alpha?, let window?) where window.isSameOccupant(as: session.window):
            let restored = window.with { $0.opacity = alpha }
            windows[session.windowID] = restored
            return [restored.settingAlpha(alpha)] + reveal
        default: return reveal
        }
    }

    private mutating func commitDrag(_ current: DragSession, at event: DragHoverEvent, for window: WindowSnapshot) -> [DesktopEffect] {
        let session = current.retargeted(to: event, in: self)
        let released = releaseDrag(current, revealing: session.target?.stash)
        switch session.target {
        case .stash(let stashed): return released + revealStash([(stashed, .revealed)]) + focus(stashed)
        case .tile(let plan, _): return released + drop(plan)
        case .zone(let selection, let frame): return released + snap(window, into: (selection, frame), history: session.history)
        case .place(let placement, _, let display): return released + place(window.id, at: placement, on: display, history: session.history)
        case nil where session.followsNativeResize:
            let frame = event.nativeResize?.bounds ?? window.frame
            windows[window.id]?.frame = frame
            saveFrameHistory(frame, after: session.departures[window.id], for: window, on: session.sourceDisplay)
            return released + follow(session, to: .native(frame), finishing: true)
        case nil where !session.grip.isModifierDrag:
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
            switch session.geometry {
            case .split(let plan) where session.grip.isModifierDrag:
                layoutWorkspaces[plan.workspace] = layoutWorkspaces[plan.workspace]?.with { workspace in workspace.tiling = plan.restoring(workspace.tiling) }
            default: break
            }
            return releaseDrag(session)
        case .dragging(let session) where session.target?.stash == id || session.target?.tile?.0.guide.id == id:
            interactionMode = .dragging(session.with { $0.target = nil })
            return []
        case .radial(let session) where session.target?.id == id: return exitInteractionMode()
        default: return []
        }
    }

    private mutating func revealStash(from previous: WindowSnapshot.ID?, to next: WindowSnapshot.ID?) -> [DesktopEffect] {
        revealStash(previous == next ? [] : [previous.map { id in (id, StashReveal.hidden) }, next.map { id in (id, StashReveal.revealed) }].compactMap(\.self))
    }

    // --- [GEOMETRY]

    mutating func followNativeResize(of window: WindowSnapshot, after previous: CGRect) -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session) where session.followsNativeResize && window.isSameOccupant(as: session.window):
            previous.size != window.frame.size || session.split != nil && previous != window.frame ? follow(session, to: .native(window.frame)) : []
        default: []
        }
    }

    private mutating func follow(_ session: DragSession, to position: DragSession.Position, finishing: Bool = false) -> [DesktopEffect] {
        let id = session.windowID
        let history: FrameHistoryPolicy = finishing ? session.history : .skip
        switch (session.geometry, session.grip.kind, position) {
        case (.split(let plan), _, _): return resizeSplit(plan, to: position, finishing: finishing)
        case (.move(let origin), _, .pointer(let cursor)):
            let delta = session.grip.travel(to: cursor)
            let frame = origin.offsetBy(dx: delta.dx, dy: delta.dy)
            let home = windows[id].flatMap { display(for: $0) }
            return (displays.display(holding: frame, preferring: home?.id) ?? home).map { display in
                frame == origin && windows[id]?.frame == origin ? [] : place(id, at: WindowPlacement(frame: frame, bounds: display.bounds.union(frame)), on: display, history: history)
            } ?? []
        case (.resize(let resize), .resize(let edges), _):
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
        default: return []
        }
    }
}
