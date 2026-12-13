internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Tagged
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct DragSession: Equatable, Sendable {
    // --- [TARGETS]

    @CasePathable @dynamicMemberLookup enum Target: Equatable, Sendable {
        case stash(WindowSnapshot.ID)
        case tile(TileDropPlan, guide: DragDropTarget)
        case zone(ZonePreview, on: DisplayFrame)
        case place(WindowPlacement, across: [CGRect], zones: [Int], on: DisplayFrame)
    }

    // --- [PROPERTIES]

    let windowID: WindowSnapshot.ID
    let kind: DragKind
    let split: SplitResizePlan?
    var origins: [WindowSnapshot.ID: CGRect]
    let sourceDisplay: DisplayFrame?
    let followsNativeResize: Bool
    let originCursor: CGPoint
    let originalOpacity: Float?
    var cursor: CGPoint
    var target: Target?
    fileprivate var constraints: [WindowSnapshot.ID: [LayoutAxis: ClosedRange<CGFloat>]] = [:]
    fileprivate var resized: Set<WindowSnapshot.ID> = []

    func retargeted(to event: DragHoverEvent, in state: DesktopState) -> Self {
        let stashed: WindowSnapshot.ID? =
            switch kind {
            case .move: state.stashedWindow(at: event.cursor).flatMap { id in id == windowID ? nil : id }
            case .resize: nil
            }
        let zone = event.zonePreview.flatMap { zone in
            DisplayFrame.greatestOverlap(for: zone.frame, in: state.displays).map { display in
                switch DisplayFrame.classifyOverlap(frame: zone.frame, with: display.bounds) {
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
                    state.placement(of: snap.action, for: window, on: display).map { placement in Target.place(placement, across: [placement.frame], zones: [], on: display) }
                }
            }
        }
        let tile = event.dropTarget.flatMap { target in state.tileDrop(target, dragging: windowID).map { plan in Target.tile(plan, guide: target) } }
        let drop = event.multiZoneSpanningRequested ? zone ?? tile : tile ?? zone
        let resolved = kind == .move ? stashed.map(Target.stash) ?? drop ?? snap : nil
        var session = self
        session.cursor = event.cursor
        session.target = event.phase == .ended && !event.isModifierDrag && resolved != target ? nil : resolved
        return session
    }

    // --- [EFFECTS]

    var release: [DesktopEffect] { (originalOpacity.map { alpha in [DesktopEffect.setWindowAlpha(windowID: windowID, alpha: alpha)] } ?? []) + [.hideZonePreview] }

    func preview(in state: DesktopState) -> DesktopEffect {
        let window = state.windows[windowID]
        let frame = origins[windowID] ?? window?.frame
        let radii = window?.cornerRadii
        let snapshot: ZonePreviewSnapshot? =
            switch target {
            case .zone(let zone, let display):
                ZonePreviewSnapshot(
                    displayID: display.id, canvasBounds: display.bounds, zoneRects: state.zones.layouts[zone.layoutID]?.resolvedZoneRects(in: display.usableBounds) ?? [zone.frame],
                    activeIndices: Set(zone.zoneIndices), spannedIndices: zone.zoneIndices.count > 1 ? Set(zone.zoneIndices) : [], windowFrame: frame, windowCornerRadii: radii,
                    displays: state.displays, isSnapping: true)
            case .place(let placement, let slices, let zones, let display):
                ZonePreviewSnapshot(
                    displayID: display.id, canvasBounds: display.bounds.union(placement.frame), zoneRects: slices, activeIndices: Set(slices.indices),
                    spannedIndices: zones.count > 1 ? Set(slices.indices) : [], windowFrame: frame, windowCornerRadii: radii, displays: state.displays, isSnapping: true)
            case .tile(let plan, let guide):
                ZonePreviewSnapshot(
                    displayID: plan.display.id, canvasBounds: plan.display.bounds, zoneRects: [plan.previewFrame], activeIndices: [0], guide: .init(bounds: guide.bounds, zone: guide.zone),
                    windowFrame: frame, windowCornerRadii: radii, displays: state.displays, isSnapping: true)
            case .stash, nil: nil
            }
        return snapshot.map { snapshot in .presentZonePreview(snapshot: snapshot, cursor: cursor) } ?? .hideZonePreview
    }

    // --- [GEOMETRY]

    func frames(to cursor: CGPoint, in state: DesktopState, observed: CGRect? = nil) -> (frames: [WindowSnapshot.ID: CGRect], display: DisplayFrame, bounds: CGRect)? {
        let delta = CGVector(dx: cursor.x - originCursor.x, dy: cursor.y - originCursor.y)
        let home = state.windows[windowID].flatMap { window in state.display(for: window) }
        let solved: (frames: [WindowSnapshot.ID: CGRect], display: DisplayFrame, bounds: CGRect)? =
            switch kind {
            case .move:
                origins[windowID].map { origin in origin.offsetBy(dx: delta.dx, dy: delta.dy) }.flatMap { frame in
                    (DisplayFrame.greatestOverlap(for: frame, in: state.displays, preferring: home?.id) ?? home).map { display in ([windowID: frame], display, display.bounds.union(frame)) }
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
                        ?? origins[windowID].flatMap { origin in
                            WindowPlacement.resolve(.resize(edges: edges, delta: delta, pinThreshold: 0), inWorkArea: bounds, currentFrame: origin, minimumSize: minima[windowID] ?? base)?.frame
                        }
                    let frames =
                        observed != nil && observed == origins[windowID]
                        ? origins
                        : proposed.map { frame in
                            origins.resizingCooperatively(
                                windowID, to: frame, in: bounds, tolerance: state.policy.cooperativeResizeTolerance, minSize: base, minimumSizes: minima, maximumSizes: maxima, moving: edges)
                        } ?? [:]
                    return (frames, display, bounds)
                }
            }
        return solved.map { frames, display, bounds in
            let changed = frames.filter { id, frame in state.windows[id].map { window in frame != origins[id] || (id == windowID || resized.contains(id)) && window.frame != origins[id] } == true }
            return (changed, display, bounds)
        }
    }

    func observing(frame: CGRect?, previous: CGRect?, insteadOf requested: CGRect, for id: WindowSnapshot.ID) -> Self {
        var observation = self
        switch (kind, frame) {
        case (.move, _) where id == windowID && cursor == originCursor && origins[id] == requested: observation.origins[id] = frame ?? previous ?? requested
        case (.resize, let actual?) where split == nil && origins[id] != nil:
            observation.resized.insert(id)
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
            observation.constraints[id, default: [:]].merge(learned) { _, current in current }
        default: ()
        }
        return observation
    }
}

extension DesktopState {
    // --- [DRAG]

    mutating func dragHover(_ event: DragHoverEvent) -> [DesktopEffect] {
        let session = interactionMode[case: \.dragging].flatMap { session in (event.windowID ?? session.windowID) == session.windowID ? session : nil }
        return switch (event.phase, session) {
        case (.began, _): beginDrag(event)
        case (.changed, let session?): updateDrag(session, to: event)
        case (.ended, let session?): commitDrag(session, at: event)
        case (.cancelled, let session?): cancelDrag(session)
        case (.changed, nil), (.ended, nil), (.cancelled, nil): []
        }
    }

    mutating func cancelDrag(_ session: DragSession) -> [DesktopEffect] {
        interactionMode = .idle
        let released = session.release + revealStash(from: session.target?.stash, to: nil)
        switch (session.split, session.followsNativeResize) {
        case (let split?, true): return released + (windows[session.windowID].map { window in finishSplitResize(split, at: .native(window.frame)) } ?? [])
        case (let split?, false): return released + cancelSplitResize(split)
        case (nil, _):
            session.resized.union([session.windowID]).sorted().forEach { id in
                switch windows[id] {
                case let window?: saveFrameHistory(window.frame, after: session.origins[id], for: window, on: session.sourceDisplay)
                case nil: ()
                }
            }
            return released
        }
    }

    private mutating func beginDrag(_ event: DragHoverEvent) -> [DesktopEffect] {
        (event.windowID ?? focusedWindowID).flatMap { id in windows[id] }.flatMap { window in
            let sameWindow = event.nativeResize.map { native in native.id == window.id.rawValue && native.ownerPID == window.pid && native.bounds.isFiniteNonEmpty } ?? true
            return isProjectedVisible(window) && !layoutParkedWindows.contains(window.id) && sameWindow ? window : nil
        }.map { (window: WindowSnapshot) -> [DesktopEffect] in
            let teardown = exitInteractionMode()
            let source = display(for: window)
            let restored: WindowPlacement? =
                switch (event.dragKind, source) {
                case (.move, let display?) where policy.restoreWindowFrameOnDrag:
                    ledger.initialFrame(for: window.id, mappedTo: display).map { frame in
                        let grip = window.frame.width > 0 ? min(max((event.cursor.x - window.frame.minX) / window.frame.width, 0), 1) : 0.5
                        let target = CGRect(
                            x: event.cursor.x - frame.width * grip, y: event.cursor.y - min(max(0, event.cursor.y - window.frame.minY), frame.height), width: frame.width, height: frame.height)
                        return WindowPlacement(frame: target, bounds: display.bounds.union(target), alignment: CGPoint(x: grip, y: 0))
                    }
                case (.move, _), (.resize, _): nil
                }
            let restoring = source.flatMap { display in restored.map { placement in place(window.id, at: placement, on: display, history: .skip) } } ?? []
            let nativeOrigin: CGRect? =
                switch (event.dragKind, event.isModifierDrag) {
                case (.resize, false): event.nativeResize?.bounds ?? window.frame
                case (.resize, true), (.move, _): nil
                }
            let split: SplitResizePlan? =
                switch event.dragKind {
                case .move: nil
                case .resize(let edges): splitResize(at: event.cursor, for: window.id, touching: edges, from: nativeOrigin.map(SplitResizePlan.Position.native) ?? .pointer(event.cursor))
                }
            let origins: [WindowSnapshot.ID: CGRect] =
                switch event.dragKind {
                case .move where event.isModifierDrag: [window.id: restored?.frame ?? window.frame]
                case .move: [:]
                case .resize: split == nil ? cooperativeFrames(around: window, origin: nativeOrigin) : [:]
                }
            let session = DragSession(
                windowID: window.id, kind: event.dragKind, split: split, origins: origins, sourceDisplay: source, followsNativeResize: nativeOrigin != nil, originCursor: event.cursor,
                originalOpacity: policy.makeDraggedWindowTransparent ? window.opacity : nil, cursor: event.cursor, target: nil
            ).retargeted(to: event, in: self)
            let fading: [DesktopEffect] = session.originalOpacity.map { _ in [.setWindowAlpha(windowID: window.id, alpha: policy.dragOpacity)] } ?? []
            interactionMode = .dragging(session)
            let initial = nativeOrigin.map { $0.size != window.frame.size } == true ? cooperativeResize(window.id, to: window.frame) : []
            return teardown + restoring + fading + initial + revealStash(from: nil, to: session.target?.stash) + [session.preview(in: self)]
        } ?? []
    }

    private mutating func updateDrag(_ current: DragSession, to event: DragHoverEvent) -> [DesktopEffect] {
        let moving = current.followsNativeResize ? [] : current.split.map { resizeSplit($0, to: .pointer(event.cursor)) } ?? follow(current, to: event.cursor, history: .skip)
        let session = current.retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        return moving + revealStash(from: current.target?.stash, to: session.target?.stash) + [session.preview(in: self)]
    }

    private mutating func commitDrag(_ current: DragSession, at event: DragHoverEvent) -> [DesktopEffect] {
        let session = current.retargeted(to: event, in: self)
        interactionMode = .idle
        let releasing = session.release + revealStash(from: current.target?.stash, to: session.target?.stash)
        let observed: [DesktopEffect]
        switch (current.followsNativeResize, event.nativeResize, windows[session.windowID]) {
        case (true, let native?, let window?) where native.id == window.id.rawValue && native.ownerPID == window.pid && native.bounds.isFiniteNonEmpty && native.bounds != window.frame:
            windows[window.id]?.frame = native.bounds
            observed = focusBorder(affecting: [window.id])
        default: observed = []
        }
        let dropped: [DesktopEffect] =
            windows[session.windowID].map { (window: WindowSnapshot) -> [DesktopEffect] in
                switch session.target {
                case .stash(let stashed): return dropOnStash(stashed)
                case .tile(let drop, _): return self.drop(drop)
                case .zone(let zone, let display): return snap(window, into: (zone.zoneIndices, zone.frame), on: display)
                case .place(let placement, _, _, let display): return place(window.id, at: placement, on: display)
                case nil where current.followsNativeResize:
                    switch current.split {
                    case let split?: return finishSplitResize(split, at: .native(window.frame))
                    case nil:
                        saveFrameHistory(window.frame, after: current.origins[window.id], for: window, on: current.sourceDisplay)
                        return follow(current, to: event.cursor, history: .recordFrom(current.origins, on: current.sourceDisplay), observed: window.frame)
                    }
                case nil:
                    return current.split.map { finishSplitResize($0, at: .pointer(event.cursor)) }
                        ?? follow(current, to: event.cursor, history: .recordFrom(current.origins, on: current.sourceDisplay))
                }
            } ?? []
        return releasing + dropped + observed
    }

    private mutating func follow(_ session: DragSession, to cursor: CGPoint, history: FrameHistoryPolicy, observed: CGRect? = nil) -> [DesktopEffect] {
        session.frames(to: cursor, in: self, observed: observed).map { frames, display, bounds in
            let accepted = session.followsNativeResize ? frames.filter { id, _ in id != session.windowID } : frames
            return commitFrames(accepted, on: display, history: history) { id, frame in
                switch session.kind {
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

    mutating func cooperativeResize(_ windowID: WindowSnapshot.ID, to proposedFrame: CGRect) -> [DesktopEffect] {
        switch interactionMode {
        case .dragging(let session) where session.followsNativeResize && session.windowID == windowID:
            return session.split.map { resizeSplit($0, to: .native(proposedFrame)) } ?? follow(session, to: session.cursor, history: .skip, observed: proposedFrame)
        default:
            return locate(.window(id: windowID)).map { anchor, display in
                let origins = cooperativeFrames(around: anchor)
                let bounds = display.paddedBounds(using: policy.padding)
                let frames = origins.resizingCooperatively(windowID, to: proposedFrame, in: bounds, tolerance: policy.cooperativeResizeTolerance, minSize: policy.minimumWindowSize)
                return commitFrames(frames.filter { id, frame in origins[id] != frame }, on: display) { id, frame in
                    origins[id].map { original in WindowPlacement(frame: frame, bounds: bounds, preservingEdgesOf: original) }
                }
            } ?? []
        }
    }

    private func cooperativeFrames(around anchor: WindowSnapshot, origin: CGRect? = nil) -> [WindowSnapshot.ID: CGRect] {
        let home = workspaceKey(for: anchor)
        let shown = home.flatMap { projection(for: $0) }
        let hidden = layoutParkedWindows.union(shown?.temporarilyParked ?? []).union(shown?.nativeTabs ?? [])
        return Dictionary(
            uniqueKeysWithValues: windows.values.compactMap { window in
                let eligible =
                    window.spaceID == anchor.spaceID && window.displayID == anchor.displayID && window.isVisible && !window.isFullscreen && stash.entries[window.id] == nil
                    && !hidden.contains(window.id) && window.nativeMembershipConfirmed && (window.isSticky || workspaceKey(for: window) == home)
                return eligible ? (window.id, window.id == anchor.id ? origin ?? window.frame : window.frame) : nil
            })
    }
}
