internal import Algorithms
internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import Tagged
internal import Desktop
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct DragSession: Equatable, Sendable {
    // --- [TARGETS]

    @CasePathable @dynamicMemberLookup enum Target: Equatable, Sendable {
        case stash(WindowSnapshot.ID)
        case tile(TileDropPlan)
        case zone(ZonePreview, on: DisplayFrame)
        case place(CGRect, across: [CGRect], zones: [Int], on: DisplayFrame)
    }

    // --- [PROPERTIES]

    let windowID: WindowSnapshot.ID
    let kind: DragKind
    let split: SplitResizePlan?
    let origins: [WindowSnapshot.ID: CGRect]
    let originCursor: CGPoint
    let originalOpacity: Float?
    var cursor: CGPoint
    var target: Target?

    consuming func retargeted(to event: DragHoverEvent, in state: DesktopState) -> Self {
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
                    Target.place(zone.frame, across: state.displays.map { other in other.bounds.intersection(zone.frame) }.filter(\.isFiniteNonEmpty), zones: zone.zoneIndices, on: display)
                }
            }
        }
        let snap = event.snapPreview.flatMap { snap in
            state.windows[windowID].flatMap { window in
                (state.display(id: snap.displayID) ?? state.display(for: window)).flatMap { display in
                    state.frame(of: snap.action, for: window, on: display).map { frame in Target.place(frame, across: [frame], zones: [], on: display) }
                }
            }
        }
        let tile: Target? =
            switch (kind, event.phase, target?.tile) {
            case let (.move, .ended, plan?) where event.dropZone == plan.zone && plan.targetFrame.contains(event.cursor): .tile(plan)
            case (.move, _, _): event.dropZone.flatMap { state.tileDrop($0, dragging: windowID, at: event.cursor) }.map(Target.tile)
            case (.resize, _, _): nil
            }
        let precedence: [Target?] = [stashed.map(Target.stash)] + (event.multiZoneSpanningRequested ? [zone, tile] : [tile, zone]) + [snap]
        cursor = event.cursor
        target = split == nil ? precedence.firstNonNil(\.self) : nil
        return self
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
            case .place(let targetFrame, let slices, let zones, let display):
                ZonePreviewSnapshot(
                    displayID: display.id, canvasBounds: display.bounds.union(targetFrame), zoneRects: slices, activeIndices: Set(slices.indices),
                    spannedIndices: zones.count > 1 ? Set(slices.indices) : [], windowFrame: frame, windowCornerRadii: radii, displays: state.displays, isSnapping: true)
            case .tile(let plan):
                ZonePreviewSnapshot(
                    displayID: plan.display.id, canvasBounds: plan.display.bounds, zoneRects: [plan.previewFrame], activeIndices: [0], guide: .init(bounds: plan.targetFrame, zone: plan.zone),
                    windowFrame: frame, windowCornerRadii: radii,
                    displays: state.displays, isSnapping: true)
            case .stash, nil: nil
            }
        return snapshot.map { snapshot in .presentZonePreview(snapshot: snapshot, cursor: cursor) } ?? .hideZonePreview
    }

    // --- [GEOMETRY]

    func frames(to cursor: CGPoint, in state: DesktopState) -> (frames: [WindowSnapshot.ID: CGRect], display: DisplayFrame)? {
        let previous = solved(at: self.cursor, in: state)?.frames ?? [:]
        return solved(at: cursor, in: state).map { frames, display in (frames.filter { id, frame in state.windows[id] != nil && (frame != origins[id] || previous[id] != origins[id]) }, display) }
    }

    private func solved(at cursor: CGPoint, in state: DesktopState) -> (frames: [WindowSnapshot.ID: CGRect], display: DisplayFrame)? {
        let delta = CGVector(dx: cursor.x - originCursor.x, dy: cursor.y - originCursor.y)
        let home = state.windows[windowID].flatMap { window in state.display(for: window) }
        return switch kind {
        case .move:
            origins[windowID].map { origin in origin.offsetBy(dx: delta.dx, dy: delta.dy) }.flatMap { frame in
                (DisplayFrame.greatestOverlap(for: frame, in: state.displays) ?? home).map { display in ([windowID: frame], display) }
            }
        case .resize(let edges):
            home.map { display in
                let proposed = origins[windowID].flatMap { origin in
                    WindowPlacement.resolve(
                        .resize(edges: edges, delta: delta, pinThreshold: 0), in: display.paddedBounds(using: state.policy.padding), currentFrame: origin, minimumSize: state.policy.minimumWindowSize)
                }
                return (proposed.map { placement in state.cooperativeFrames(resizing: windowID, to: placement.frame, among: origins, on: display) } ?? [:], display)
            }
        }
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
        return released + (session.split.map { cancelSplitResize($0) } ?? follow(session, to: session.cursor, history: .recordFrom(session.origins)))
    }

    private mutating func beginDrag(_ event: DragHoverEvent) -> [DesktopEffect] {
        (event.windowID ?? focusedWindowID).flatMap { id in windows[id] }.map { (window: WindowSnapshot) -> [DesktopEffect] in
            let teardown = exitInteractionMode()
            let restored: CGRect? =
                switch event.dragKind {
                case .move where policy.restoreWindowFrameOnDrag:
                    display(for: window).flatMap { display in ledger.initialFrame(for: window.id, mappedTo: display) }.map { frame in
                        let grip = window.frame.width > 0 ? min(max((event.cursor.x - window.frame.minX) / window.frame.width, 0), 1) : 0.5
                        return CGRect(
                            x: event.cursor.x - frame.width * grip, y: event.cursor.y - min(max(0, event.cursor.y - window.frame.minY), frame.height), width: frame.width, height: frame.height)
                    }
                case .move, .resize: nil
                }
            let restoring = restored.map { frame in commitFrames([window.id: frame], history: .skip) } ?? []
            let split: SplitResizePlan? =
                switch event.dragKind {
                case .move: nil
                case .resize(let edges): splitResize(at: event.cursor, for: window.id, touching: edges)
                }
            let origins: [WindowSnapshot.ID: CGRect] =
                switch event.dragKind {
                case .move where event.isModifierDrag: [window.id: restored ?? window.frame]
                case .move: [:]
                case .resize: split == nil ? cooperativeFrames(around: window) : [:]
                }
            let session = DragSession(
                windowID: window.id, kind: event.dragKind, split: split, origins: origins, originCursor: event.cursor, originalOpacity: policy.makeDraggedWindowTransparent ? window.opacity : nil,
                cursor: event.cursor, target: nil
            ).retargeted(to: event, in: self)
            let fading: [DesktopEffect] = session.originalOpacity.map { _ in [.setWindowAlpha(windowID: window.id, alpha: policy.dragOpacity)] } ?? []
            interactionMode = .dragging(session)
            return teardown + restoring + fading + revealStash(from: nil, to: session.target?.stash) + [session.preview(in: self)]
        } ?? []
    }

    private mutating func updateDrag(_ current: DragSession, to event: DragHoverEvent) -> [DesktopEffect] {
        let moving = current.split.map { resizeSplit($0, to: event.cursor) } ?? follow(current, to: event.cursor, history: .skip)
        let session = current.retargeted(to: event, in: self)
        interactionMode = .dragging(session)
        return moving + revealStash(from: current.target?.stash, to: session.target?.stash) + [session.preview(in: self)]
    }

    private mutating func commitDrag(_ current: DragSession, at event: DragHoverEvent) -> [DesktopEffect] {
        let session = current.retargeted(to: event, in: self)
        interactionMode = .idle
        let releasing = session.release + revealStash(from: current.target?.stash, to: session.target?.stash)
        let dropped: [DesktopEffect] =
            windows[session.windowID].map { (window: WindowSnapshot) -> [DesktopEffect] in
                switch session.target {
                case .stash(let stashed): dropOnStash(stashed)
                case .tile(let drop): self.drop(drop)
                case .zone(let zone, let display): snap(window, into: (zone.zoneIndices, zone.frame), on: display)
                case .place(let frame, _, _, let display): commitFrames([window.id: frame], on: display)
                case nil: current.split.map { finishSplitResize($0, at: event.cursor) } ?? follow(current, to: event.cursor, history: .recordFrom(current.origins))
                }
            } ?? []
        return releasing + dropped
    }

    private mutating func follow(_ session: DragSession, to cursor: CGPoint, history: FrameHistoryPolicy) -> [DesktopEffect] {
        session.frames(to: cursor, in: self).map { frames, display in commitFrames(frames, on: display, history: history) } ?? []
    }

    private mutating func revealStash(from previous: WindowSnapshot.ID?, to next: WindowSnapshot.ID?) -> [DesktopEffect] {
        revealStash(previous == next ? [] : [previous.map { id in (id, StashReveal.hidden) }, next.map { id in (id, StashReveal.revealed) }].compactMap(\.self))
    }

    // --- [COOPERATIVE_RESIZE]

    mutating func cooperativeResize(_ windowID: WindowSnapshot.ID, to proposedFrame: CGRect) -> [DesktopEffect] {
        locate(.window(id: windowID)).map { anchor, display in
            let origins = cooperativeFrames(around: anchor)
            return commitFrames(cooperativeFrames(resizing: windowID, to: proposedFrame, among: origins, on: display).filter { id, frame in origins[id] != frame }, on: display)
        } ?? []
    }

    private func cooperativeFrames(around anchor: WindowSnapshot) -> [WindowSnapshot.ID: CGRect] {
        windows.filter { id, window in (window.spaceID, window.displayID) == (anchor.spaceID, anchor.displayID) && window.isVisible && !window.isFullscreen && stash.entries[id] == nil }.mapValues(
            \.frame)
    }

    fileprivate func cooperativeFrames(resizing windowID: WindowSnapshot.ID, to proposed: CGRect, among origins: [WindowSnapshot.ID: CGRect], on display: DisplayFrame) -> [WindowSnapshot.ID: CGRect] {
        origins.resizingCooperatively(windowID, to: proposed, in: display.paddedBounds(using: policy.padding), tolerance: policy.cooperativeResizeTolerance, minSize: policy.minimumWindowSize)
    }
}
