internal import CasePaths
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import IdentifiedCollections
internal import Pointer
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct DragSession: Editable, Equatable, Sendable {
    @CasePathable @dynamicMemberLookup enum Target: Equatable, Sendable {
        case stash(WindowSnapshot)
        case tile(TileDropPlan, guide: DragDropTarget)
        case zone(ZonePreview.Selection, frame: CGRect)
        case place(WindowPlacement, across: [ZonePreview.Selection], on: Display)
    }

    let grip: DragGrip
    let window: WindowSnapshot
    let split: SplitResizePlan?
    let departures: [WindowSnapshot.ID: CGRect]
    var origins: [WindowSnapshot.ID: CGRect]
    let sourceDisplay: Display?
    let originalOpacity: Float?
    var cursor: CGPoint
    var target: Target?
    fileprivate var constraints: [WindowSnapshot.ID: [LayoutAxis: ClosedRange<CGFloat>]] = [:]
    fileprivate var resized: Set<WindowSnapshot.ID> = []

    var windowID: WindowSnapshot.ID { window.id }

    var followsNativeResize: Bool { !grip.isModifierDrag && grip.kind != .move }

    fileprivate func accepts(_ next: DragGrip) -> Bool {
        let isUntimed =
            switch (grip.beganAt, grip.creationRank, next.beganAt, next.creationRank) {
            case (nil, nil, nil, nil): true
            default: false
            }
        return grip == next || isUntimed && (grip.window, grip.kind, grip.isModifierDrag) == (next.window, next.kind, next.isModifierDrag)
    }

    fileprivate func involves(_ id: WindowSnapshot.ID) -> Bool {
        let plan = target?.tile?.0
        return windowID == id || origins[id] != nil || split?.participants[id] != nil || target?.stash?.id == id || plan?.source.id == id || plan?.guide.id == id
    }

    // --- [TARGETS]

    func retargeted(to event: DragHoverEvent, in state: DesktopState) -> Self {
        let resolved = grip.kind == .move ? resolve(event, in: state) : nil
        return with { session in
            session.cursor = event.cursor
            session.target = event.phase == .ended && !grip.isModifierDrag && resolved != target ? nil : resolved
        }
    }

    private func resolve(_ event: DragHoverEvent, in state: DesktopState) -> Target? {
        let stashed = state.stashedWindow(at: event.cursor).flatMap { id in id == windowID ? nil : state.windows[id] }
        let tile: () -> Target? = {
            event.dropTarget.flatMap { guide -> Target? in
                let held = target?.tile.flatMap { plan, current in current == guide && event.phase == .changed && state.accepts(plan) ? plan : nil }
                return (held ?? state.tileDrop(guide, dragging: windowID)).map { plan in .tile(plan, guide: guide) }
            }
        }
        let zone: () -> Target? = { event.zonePreview.flatMap { preview in zoned(preview, in: state) } }
        let edge: () -> Target? = {
            event.snapPreview.flatMap { snap in
                (event.snapDisplay ?? state.display(id: snap.displayID)).flatMap { display in display.id == snap.displayID && state.display(id: display.id) == display ? display : nil }.flatMap { display in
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
        switch (preview.selections.allSatisfy(state.accepts), Set(preview.selections.map(\.surface)).count, preview.selections.first) {
        case (true, 1, let selection?): .zone(selection, frame: preview.frame)
        case (true, 2..., _):
            state.displays.display(holding: preview.frame).map { display in
                .place(WindowPlacement(frame: preview.frame, bounds: display.bounds.union(preview.frame)), across: preview.selections, on: display)
            }
        default: nil
        }
    }

    func preview(in state: DesktopState) -> ZonePreviewSnapshot? {
        let window = state.windows[windowID]?.with { window in window.frame = origins[windowID] ?? window.frame }
        let snapshot: ZonePreviewSnapshot? =
            switch target {
            case .zone(let zone, _):
                ZonePreviewSnapshot(
                    on: zone.display, zoneRects: zone.zones.rects, activeIndices: Set(zone.indices), spannedIndices: zone.indices.count > 1 ? Set(zone.indices) : [], window: window, isSnapping: true)
            case .place(let placement, let selections, let display):
                ZonePreviewSnapshot(of: placement.frame, spanning: selections.count > 1, on: display, among: state.displays, window: window)
            case .tile(let plan, let guide):
                ZonePreviewSnapshot(on: plan.display, zoneRects: [plan.previewFrame], activeIndices: [0], window: window, isSnapping: true).with { snapshot in snapshot.guide = guide }
            case .stash, nil: nil
            }
        return snapshot?.with { snapshot in snapshot.cursor = cursor }
    }

    // --- [FRAMES]

    private func limits(of id: WindowSnapshot.ID, base: CGSize) -> (minimum: CGSize, maximum: CGSize) {
        let width = constraints[id]?[.horizontal] ?? 0 ... .infinity
        let height = constraints[id]?[.vertical] ?? 0 ... .infinity
        return (
            CGSize(width: min(max(base.width, width.lowerBound), width.upperBound), height: min(max(base.height, height.lowerBound), height.upperBound)),
            CGSize(width: width.upperBound, height: height.upperBound)
        )
    }

    func frames(to cursor: CGPoint, in state: DesktopState, observed: CGRect? = nil) -> (frames: [WindowSnapshot.ID: CGRect], display: Display, bounds: CGRect)? {
        let delta = grip.travel(to: cursor)
        let home = state.windows[windowID].flatMap { window in state.display(for: window) }
        let solved: (frames: [WindowSnapshot.ID: CGRect], display: Display, bounds: CGRect)? =
            switch grip.kind {
            case .move:
                origins[windowID].map { origin in origin.offsetBy(dx: delta.dx, dy: delta.dy) }.flatMap { frame in
                    (state.displays.display(holding: frame, preferring: home?.id) ?? home).map { display in ([windowID: frame], display, display.bounds.union(frame)) }
                }
            case .resize(let edges):
                (sourceDisplay.flatMap { source in state.display(id: source.id) } ?? home).map { display in
                    let base = state.policy.minimumWindowSize
                    let bounds = display.paddedBounds(using: state.policy.padding)
                    let proposed =
                        observed
                        ?? origins[windowID].flatMap { origin in
                            WindowPlacement(.resize(edges: edges, delta: delta), in: bounds, current: origin, minimumSize: limits(of: windowID, base: base).minimum)?.frame
                        }
                    let resized = proposed.map { frame in
                        origins.resizingCooperatively(
                            windowID, to: frame, in: bounds, tolerance: state.policy.cooperativeResizeTolerance, minimumSize: { id in limits(of: id, base: base).minimum },
                            maximumSize: { id in constraints[id] == nil ? nil : limits(of: id, base: base).maximum }, moving: edges)
                    }
                    return (observed != nil && observed == origins[windowID] ? origins : resized ?? [:], display, bounds)
                }
            }
        return solved.map { frames, display, bounds in
            let changed = frames.filter { id, frame in state.windows[id].map { window in frame != origins[id] || (id == windowID || resized.contains(id)) && window.frame != origins[id] } == true }
            return (changed, display, bounds)
        }
    }

    func observing(frame: CGRect?, previous: CGRect?, insteadOf requested: CGRect, for id: WindowSnapshot.ID) -> Self {
        switch (grip.kind, frame) {
        case (.move, _) where id == windowID && cursor == grip.origin && origins[id] == requested: with { session in session.origins[id] = frame ?? previous ?? requested }
        case (.resize, let actual?) where split == nil && origins[id] != nil:
            with { session in
                session.resized.insert(id)
                session.constraints[id, default: [:]].merge(learned(actual.size, from: previous?.size, insteadOf: requested.size, for: id)) { _, current in current }
            }
        default: self
        }
    }

    private func learned(_ actual: CGSize, from previous: CGSize?, insteadOf requested: CGSize, for id: WindowSnapshot.ID) -> [(LayoutAxis, ClosedRange<CGFloat>)] {
        let tolerance = FrameWritePolicy.tracking.readBackTolerance
        return LayoutAxis.allCases.compactMap { axis in
            let (actual, requested) = (actual[keyPath: axis.length], requested[keyPath: axis.length])
            let isTested = previous.map { size in abs(size[keyPath: axis.length] - requested) > tolerance } == true
            let prior = constraints[id]?[axis] ?? 0 ... .infinity
            return switch actual - requested {
            case let excess where isTested && excess > tolerance: (axis, actual...(prior.upperBound >= actual ? prior.upperBound : .infinity))
            case let deficit where isTested && deficit < -tolerance: (axis, (prior.lowerBound <= actual ? prior.lowerBound : 0)...actual)
            default: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [DRAG]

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
        let restored: WindowPlacement? =
            switch (grip.kind, source) {
            case (.move, let display?) where policy.restoreWindowFrameOnDrag:
                managed[window.id]?.history?.initialFrame(in: display.usableBounds).map { frame in
                    let fraction = (grip.origin.clamped(to: anchor).x - anchor.minX) / anchor.width
                    let target = CGRect(x: grip.origin.x - frame.width * fraction, y: grip.origin.y - min(max(0, grip.origin.y - anchor.minY), frame.height), width: frame.width, height: frame.height)
                    return WindowPlacement(frame: target, bounds: display.bounds.union(target), alignment: CGPoint(x: fraction, y: 0))
                }
            default: nil
            }
        let restoring = source.flatMap { display in restored.map { placement in place(window.id, at: placement, on: display, history: .skip) } } ?? []
        let split = splitResize(for: window, using: grip, from: anchor)
        let origins: [WindowSnapshot.ID: CGRect] =
            switch (grip.kind, split) {
            case (.move, _) where grip.isModifierDrag: [window.id: restored?.frame ?? anchor]
            case (.resize, nil): cooperativeFrames(around: window, origin: anchor)
            default: [:]
            }
        let departures = split != nil ? [:] : grip.kind == .move || origins.isEmpty ? [window.id: anchor] : origins
        let fade: (original: Float?, effects: [DesktopEffect]) =
            switch window.opacity {
            case let alpha where policy.makeDraggedWindowTransparent && alpha != policy.dragOpacity: (alpha, [window.settingAlpha(policy.dragOpacity)])
            default: (nil, [])
            }
        let session = DragSession(
            grip: grip, window: window, split: split, departures: departures, origins: origins, sourceDisplay: source, originalOpacity: fade.original, cursor: event.cursor, target: nil
        ).retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        let initial = followNativeResize(of: window, after: anchor)
        return teardown + restoring + fade.effects + initial + revealStash(from: nil, to: session.target?.stash?.id)
    }

    private mutating func updateDrag(_ current: DragSession, to event: DragHoverEvent) -> [DesktopEffect] {
        let moving = current.followsNativeResize ? [] : current.split.map { resizeSplit($0, to: .pointer(event.cursor)) } ?? follow(current, to: event.cursor, history: .skip)
        let session = current.retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        return moving + revealStash(from: current.target?.stash?.id, to: session.target?.stash?.id)
    }

    private mutating func releaseDrag(_ session: DragSession, revealing next: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        interactionMode = .idle
        let reveal = revealStash(from: session.target?.stash?.id, to: next)
        let restored = session.originalOpacity.flatMap { alpha in
            windows[session.windowID].flatMap { window in window.isSameOccupant(as: session.window) ? window.with { window in window.opacity = alpha } : nil }
        }
        windows[session.windowID] = restored ?? windows[session.windowID]
        return (restored.map { window in [window.settingAlpha(window.opacity)] } ?? []) + reveal
    }

    private mutating func commitDrag(_ current: DragSession, at event: DragHoverEvent, for window: WindowSnapshot) -> [DesktopEffect] {
        let session = current.retargeted(to: event, in: self)
        let released = releaseDrag(current, revealing: session.target?.stash?.id)
        let history = FrameHistoryPolicy.recordFrom(session.departures, on: session.sourceDisplay)
        switch session.target {
        case .stash(let stashed): return released + (self.current(stashed).map { stashed in dropOnStash(stashed.id) } ?? [])
        case .tile(let plan, _): return released + drop(plan)
        case .zone(let selection, let frame): return released + snap(window, into: (selection, frame), on: selection.display, history: history)
        case .place(let placement, _, let display): return released + place(window.id, at: placement, on: display, history: history)
        case nil where session.followsNativeResize:
            let frame = event.nativeResize?.bounds ?? window.frame
            windows[window.id]?.frame = frame
            switch session.split {
            case let split?: return released + finishSplitResize(split, at: .native(frame))
            case nil:
                saveFrameHistory(frame, after: session.departures[window.id], for: window, on: session.sourceDisplay)
                return released + follow(session, to: event.cursor, history: history, observed: frame)
            }
        case nil where !session.grip.isModifierDrag:
            saveFrameHistory(window.frame, after: session.departures[window.id], for: window, on: session.sourceDisplay)
            return released
        case nil: return released + (session.split.map { finishSplitResize($0, at: .pointer(event.cursor)) } ?? follow(session, to: event.cursor, history: history))
        }
    }

    mutating func cancelDrag(_ session: DragSession) -> [DesktopEffect] {
        let released = releaseDrag(session)
        switch (session.split, session.followsNativeResize) {
        case (let split?, true): return released + (windows[session.windowID].map { window in finishSplitResize(split, at: .native(window.frame)) } ?? [])
        case (let split?, false): return released + cancelSplitResize(split)
        case (nil, _):
            session.resized.union([session.windowID]).sorted().compactMap { windows[$0] }.forEach { window in
                saveFrameHistory(window.frame, after: session.departures[window.id], for: window, on: session.sourceDisplay)
            }
            return released
        }
    }

    mutating func retireInteraction(involving id: WindowSnapshot.ID) -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session) where session.involves(id): releaseDrag(session)
        case .radial(let session) where session.target?.id == id: cancelRadial()
        default: []
        }
    }

    private mutating func follow(_ session: DragSession, to cursor: CGPoint, history: FrameHistoryPolicy, observed: CGRect? = nil) -> [DesktopEffect] {
        session.frames(to: cursor, in: self, observed: observed).map { frames, display, bounds in
            let accepted = session.followsNativeResize ? frames.filter { id, _ in id != session.windowID } : frames
            return commitFrames(accepted, on: display, history: history) { id, frame in
                switch session.grip.kind {
                case .move: WindowPlacement(frame: frame, bounds: bounds)
                case .resize: session.origins[id].map { original in WindowPlacement(frame: frame, bounds: bounds, preservingEdgesOf: original) }
                }
            }
        } ?? []
    }

    private mutating func revealStash(from previous: WindowSnapshot.ID?, to next: WindowSnapshot.ID?) -> [DesktopEffect] {
        revealStash(previous == next ? [] : [previous.map { id in (id, StashReveal.hidden) }, next.map { id in (id, StashReveal.revealed) }].compactMap(\.self))
    }

    // --- [COOPERATIVE_RESIZE]

    mutating func followNativeResize(of window: WindowSnapshot, after previous: CGRect) -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session) where session.followsNativeResize && window.isSameOccupant(as: session.window):
            switch session.split {
            case let plan? where previous != window.frame: resizeSplit(plan, to: .native(window.frame))
            case nil where previous.size != window.frame.size: follow(session, to: session.cursor, history: .skip, observed: window.frame)
            default: []
            }
        default: []
        }
    }

    private func cooperativeFrames(around anchor: WindowSnapshot, origin: CGRect) -> [WindowSnapshot.ID: CGRect] {
        let home = workspaceKey(for: anchor)
        let shown = home.flatMap { projection(for: $0) }
        let hidden = parkedWindows.union(shown?.temporarilyParked ?? []).union(shown?.nativeTabs ?? [])
        return windows.compactMapKeyedValues { id, window in
            switch id {
            case anchor.id: origin
            case _
            where window.spaceID == anchor.spaceID && window.displayID == anchor.displayID && window.isVisible && !window.isFullscreen && stash[id: id] == nil && !hidden.contains(id)
                && window.nativeMembershipConfirmed && (window.isSticky || workspaceKey(for: window) == home):
                window.frame
            default: nil
            }
        }
    }
}
