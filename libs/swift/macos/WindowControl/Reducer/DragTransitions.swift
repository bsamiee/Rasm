internal import CasePaths
internal import CoreGraphics
internal import Desktop
internal import IdentifiedCollections
internal import Pointer
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct DragSession: Equatable, Sendable {
    @CasePathable @dynamicMemberLookup enum Target: Equatable, Sendable {
        case stash(WindowSnapshot.ID)
        case tile(TileDropPlan, guide: DragDropTarget)
        case zone(ZonePreview, on: Display)
        case place(WindowPlacement, across: [CGRect], zones: [Int], on: Display)
    }

    let grip: DragGrip
    let creationRank: Int
    let split: SplitResizePlan?
    var origins: [WindowSnapshot.ID: CGRect]
    let sourceDisplay: Display?
    let originalOpacity: Float?
    var cursor: CGPoint
    var target: Target?
    fileprivate var constraints: [WindowSnapshot.ID: [LayoutAxis: ClosedRange<CGFloat>]] = [:]
    fileprivate var resized: Set<WindowSnapshot.ID> = []

    var windowID: WindowSnapshot.ID { grip.windowID }

    var followsNativeResize: Bool { !grip.isModifierDrag && grip.kind != .move }

    func matches(_ window: WindowSnapshot) -> Bool {
        window.creationRank == creationRank && window.id == windowID && window.pid == grip.window.ownerPID && (grip.window.ownerConnectionID ?? window.ownerConnection) == window.ownerConnection
    }

    fileprivate func accepts(_ next: DragGrip) -> Bool {
        grip == next
            || grip.beganAt == nil && next.beganAt == nil && grip.creationRank == nil && next.creationRank == nil && grip.window == next.window && grip.kind == next.kind
                && grip.isModifierDrag == next.isModifierDrag
    }

    consuming func retargeted(to event: DragHoverEvent, in state: DesktopState) -> Self {
        let stashed: WindowSnapshot.ID? =
            switch grip.kind {
            case .move: state.stashedWindow(at: event.cursor).flatMap { id in id == windowID ? nil : id }
            case .resize: nil
            }
        let zone = event.zonePreview.flatMap { zone in
            state.displays.display(holding: zone.frame).map { display in
                switch zone.frame.overlap(with: display.bounds) {
                case .inside: Target.zone(zone, on: display)
                case .contains, .partial, .disjoint:
                    Target.place(
                        WindowPlacement(frame: zone.frame, bounds: display.bounds.union(zone.frame)),
                        across: state.displays.map { other in other.bounds.intersection(zone.frame) }.filter(\.isFiniteNonEmpty), zones: zone.zoneIndices, on: display)
                }
            }
        }
        let snap = event.snapPreview.flatMap { snap in
            state.windows[windowID].flatMap { window in
                (state.display(id: snap.displayID) ?? state.display(for: window)).flatMap { display in
                    state.placement(of: .region(rect: snap.region), for: window, on: display).map { placement in Target.place(placement, across: [placement.frame], zones: [], on: display) }
                }
            }
        }
        let tile = event.dropTarget.flatMap { next -> Target? in
            switch (target, event.phase) {
            case (.tile(let plan, let guide)?, .changed) where guide == next && state.layoutWorkspaces[plan.workspace]?.layout == plan.previous: target
            case (_, _): state.tileDrop(next, dragging: windowID).map { plan in .tile(plan, guide: next) }
            }
        }
        let drop = event.multiZoneSpanningRequested ? zone ?? tile : tile ?? zone
        let resolved = grip.kind == .move ? stashed.map(Target.stash) ?? drop ?? snap : nil
        cursor = event.cursor
        target =
            switch (event.phase, grip.isModifierDrag) {
            case (.ended, false) where resolved != target: nil
            default: resolved
            }
        return self
    }

    func preview(in state: DesktopState) -> ZonePreviewSnapshot? {
        let window = state.windows[windowID]
        let frame = origins[windowID] ?? window?.frame
        let radii = window?.cornerRadii
        return switch target {
        case .zone(let zone, let display):
            ZonePreviewSnapshot(
                displayID: display.id, canvasBounds: display.bounds, zoneRects: state.zones.layouts[zone.layoutID]?.resolvedZoneRects(in: display.usableBounds) ?? [zone.frame],
                activeIndices: Set(zone.zoneIndices), spannedIndices: zone.zoneIndices.count > 1 ? Set(zone.zoneIndices) : [], windowFrame: frame, windowCornerRadii: radii, displays: state.displays,
                isSnapping: true, cursor: cursor)
        case .place(let placement, let slices, let zones, let display):
            ZonePreviewSnapshot(
                displayID: display.id, canvasBounds: display.bounds.union(placement.frame), zoneRects: slices, activeIndices: Set(slices.indices),
                spannedIndices: zones.count > 1 ? Set(slices.indices) : [], windowFrame: frame, windowCornerRadii: radii, displays: state.displays, isSnapping: true, cursor: cursor)
        case .tile(let plan, let guide):
            ZonePreviewSnapshot(
                displayID: plan.display.id, canvasBounds: plan.display.bounds, zoneRects: [plan.previewFrame], activeIndices: [0], guide: guide, windowFrame: frame, windowCornerRadii: radii,
                displays: state.displays, isSnapping: true, cursor: cursor)
        case .stash, nil: nil
        }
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
                    let minima = constraints.mapValues { axes in
                        let width = axes[.horizontal] ?? 0 ... .infinity
                        let height = axes[.vertical] ?? 0 ... .infinity
                        return CGSize(width: min(max(base.width, width.lowerBound), width.upperBound), height: min(max(base.height, height.lowerBound), height.upperBound))
                    }
                    let maxima = constraints.mapValues { axes in CGSize(width: axes[.horizontal]?.upperBound ?? .infinity, height: axes[.vertical]?.upperBound ?? .infinity) }
                    let bounds = display.paddedBounds(using: state.policy.padding)
                    let proposed =
                        observed
                        ?? origins[windowID].flatMap { origin in WindowPlacement(.resize(edges: edges, delta: delta), in: bounds, current: origin, minimumSize: minima[windowID] ?? base)?.frame }
                    let frames =
                        observed != nil && observed == origins[windowID]
                        ? origins
                        : proposed.map { frame in
                            origins.resizingCooperatively(
                                windowID, to: frame, in: bounds, tolerance: state.policy.cooperativeResizeTolerance, minimumSize: { id in minima[id] ?? base }, maximumSize: { id in maxima[id] },
                                moving: edges)
                        } ?? [:]
                    return (frames, display, bounds)
                }
            }
        return solved.map { frames, display, bounds in
            let changed = frames.filter { id, frame in state.windows[id].map { window in frame != origins[id] || (id == windowID || resized.contains(id)) && window.frame != origins[id] } == true }
            return (changed, display, bounds)
        }
    }

    consuming func observing(frame: CGRect?, previous: CGRect?, insteadOf requested: CGRect, for id: WindowSnapshot.ID) -> Self {
        switch (grip.kind, frame) {
        case (.move, _) where id == windowID && cursor == grip.origin && origins[id] == requested: origins[id] = frame ?? previous ?? requested
        case (.resize, let actual?) where split == nil && origins[id] != nil:
            resized.insert(id)
            let tolerance = FrameWritePolicy().readBackTolerance
            let limits = constraints[id]
            let learned = [.horizontal, LayoutAxis.vertical].compactMap { axis -> (LayoutAxis, ClosedRange<CGFloat>)? in
                let key = axis.lanes.length
                let actual = actual.size[keyPath: key]
                let requested = requested.size[keyPath: key]
                let tested = previous.map { abs($0.size[keyPath: key] - requested) > tolerance } ?? false
                let difference = actual - requested
                let prior = limits?[axis] ?? 0 ... .infinity
                return switch (tested, difference) {
                case (true, let excess) where excess > tolerance: (axis, actual...(prior.upperBound >= actual ? prior.upperBound : .infinity))
                case (true, let deficit) where deficit < -tolerance: (axis, (prior.lowerBound <= actual ? prior.lowerBound : 0)...actual)
                default: nil
                }
            }
            constraints[id, default: [:]].merge(learned) { _, current in current }
        default: ()
        }
        return self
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
        case (.began, let window?, _) where sameWindow && grip.matches(window) && isProjectedVisible(window) && managed[window.id]?.isParked != true:
            [grip.window.bounds, event.nativeResize?.bounds ?? window.frame].first(where: \.isFiniteNonEmpty).map { beginDrag(event, for: window, from: $0) } ?? []
        case (let phase, let window?, .dragging(let session)) where session.matches(window) && session.accepts(grip):
            switch phase {
            case .began: []
            case .changed: updateDrag(session, to: event)
            case .ended where sameWindow: commitDrag(session, at: event, for: window)
            case .ended, .cancelled: cancelDrag(session)
            }
        default: []
        }
    }

    private mutating func beginDrag(_ event: DragHoverEvent, for original: WindowSnapshot, from anchor: CGRect) -> [DesktopEffect] {
        let teardown = exitInteractionMode()
        let grip = event.grip
        windows[original.id]?.ownerConnection = original.ownerConnection ?? grip.window.ownerConnectionID
        let window = windows[original.id] ?? original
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
        let fade: (original: Float?, effects: [DesktopEffect]) =
            switch window.opacity {
            case let alpha where policy.makeDraggedWindowTransparent && alpha != policy.dragOpacity: (alpha, [window.settingAlpha(policy.dragOpacity)])
            default: (nil, [])
            }
        let session = DragSession(
            grip: grip, creationRank: window.creationRank, split: split, origins: origins, sourceDisplay: source, originalOpacity: fade.original, cursor: event.cursor, target: nil
        ).retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        let initial = followNativeResize(of: window, after: anchor)
        return teardown + restoring + fade.effects + initial + revealStash(from: nil, to: session.target?.stash)
    }

    private mutating func updateDrag(_ current: DragSession, to event: DragHoverEvent) -> [DesktopEffect] {
        let moving = current.followsNativeResize ? [] : current.split.map { resizeSplit($0, to: .pointer(event.cursor)) } ?? follow(current, to: event.cursor, history: .skip)
        let session = current.retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        return moving + revealStash(from: current.target?.stash, to: session.target?.stash)
    }

    private mutating func releaseDrag(_ session: DragSession, revealing next: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        interactionMode = .idle
        let reveal = revealStash(from: session.target?.stash, to: next)
        switch (windows[session.windowID], session.originalOpacity) {
        case (let window?, let alpha?) where session.matches(window):
            windows[window.id]?.opacity = alpha
            return [window.settingAlpha(alpha)] + reveal
        default: return reveal
        }
    }

    private mutating func commitDrag(_ current: DragSession, at event: DragHoverEvent, for window: WindowSnapshot) -> [DesktopEffect] {
        let session = current.retargeted(to: event, in: self)
        let released = releaseDrag(current, revealing: session.target?.stash)
        let history = FrameHistoryPolicy.recordFrom(session.origins, on: session.sourceDisplay)
        switch session.target {
        case .stash(let stashed): return released + dropOnStash(stashed)
        case .tile(let plan, _): return released + drop(plan)
        case .zone(let zone, let display): return released + snap(window, into: (zone.zoneIndices, zone.frame), on: display)
        case .place(let placement, _, _, let display): return released + place(window.id, at: placement, on: display)
        case nil where session.followsNativeResize:
            let frame = event.nativeResize?.bounds ?? window.frame
            windows[window.id]?.frame = frame
            switch session.split {
            case let split?: return released + finishSplitResize(split, at: .native(frame))
            case nil:
                saveFrameHistory(frame, after: session.origins[window.id], for: window, on: session.sourceDisplay)
                return released + follow(session, to: event.cursor, history: history, observed: frame)
            }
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
                saveFrameHistory(window.frame, after: session.origins[window.id], for: window, on: session.sourceDisplay)
            }
            return released
        }
    }

    mutating func retireDrag(involving windowID: WindowSnapshot.ID) -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session)
        where session.windowID == windowID || session.origins[windowID] != nil || session.split?.dividers.contains(where: { $0.edge(for: windowID) != nil }) == true
            || session.target?.stash == windowID || session.target?.tile?.0.targetID == windowID:
            return releaseDrag(session)
        default: return []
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
        case .dragging(let session) where session.followsNativeResize && session.matches(window):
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
