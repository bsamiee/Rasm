public import CoreGraphics
public import KeyLayout
internal import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PlacementTransitions {
    // --- [SESSION]

    public static func handleDragHover(
        _ event: DragHoverEvent,
        modifiers: Set<Modifier>,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let wantsSpan = event.multiZoneSpanningRequested || !modifiers.union(event.modifiers).isDisjoint(with: [.shift, .control])
        return switch event.phase {
            case .began: beginDrag(event, spanning: wantsSpan, state: &state)
            case .changed: updateDrag(event, spanning: wantsSpan, state: &state)
            case .ended: commitDrag(event, spanning: wantsSpan, state: &state)
            case .cancelled: cancelDrag(state: &state)
        }
    }

    private static func beginDrag(_ event: DragHoverEvent, spanning: Bool, state: inout DesktopState) -> [DesktopEffect] {
        guard let windowID = event.windowID ?? state.focusedWindowID, let window = state.windows[windowID] else { return [] }
        let teardown = exitCurrentMode(state: &state)
        let restoredFrame: CGRect? =
            switch (event.dragKind, state.policy.restoreWindowFrameOnDrag, state.display(for: window)) {
                case (.move, true, let display?):
                    state.ledger.initialFrame(for: windowID, mappedTo: display).map { frame in
                        let offsetX = window.frame.width > 0 ? min(max(0, (event.cursor.x - window.frame.minX) / window.frame.width), 1) : 0.5
                        let offsetY = min(max(0, event.cursor.y - window.frame.minY), frame.height)
                        return CGRect(x: event.cursor.x - frame.width * offsetX, y: event.cursor.y - offsetY, width: frame.width, height: frame.height)
                    }
                case (.move, false, _), (.move, true, nil), (.resize, _, _):
                    nil
            }
        let restored =
            restoredFrame.map { frame in
                window.with { value in value.frame = frame }
            } ?? window
        state.windows[windowID] = restored
        let restoreEffects: [DesktopEffect] =
            restoredFrame.map { frame in
                [.writeFrames([FrameWriteRequest(windowID: windowID, pid: window.pid, targetFrame: frame)])]
            } ?? []
        let cursorDisplay = state.display(containing: event.cursor)
        let zone = resolveDragZonePreview(event: event, spanning: spanning, anchor: nil, anchorDisplayID: nil, state: state)
        let baseline: [CGWindowID: CGRect] =
            switch event.dragKind {
                case .move: [:]
                case .resize: cooperativeFrames(around: window, state: state)
            }
        let activeDisplay = event.dragKind == .move ? event.snapPreview?.displayID ?? cursorDisplay?.id ?? window.displayID : window.displayID
        let session = DragSession(
            windowID: windowID,
            originFrame: restored.frame,
            currentCursor: event.cursor,
            cooperativeResizeFrames: baseline,
            isModifierDrag: event.isModifierDrag,
            velocity: event.velocity,
            dragKind: event.dragKind,
            activeDisplayID: activeDisplay,
            snapPreview: event.dragKind == .move ? event.snapPreview : nil,
            zonePreview: zone,
            anchorZoneIndex: zone?.zoneIndices.first,
            anchorDisplayID: zone != nil ? cursorDisplay?.id : nil,
            dropZone: event.dragKind == .move ? event.dropZone : nil,
            originalOpacity: state.policy.makeDraggedWindowTransparent ? window.opacity : nil,
            restoredOnDragStart: restoredFrame != nil,
        )
        state.interactionMode = .dragging(session)
        let transparency: [DesktopEffect] = session.originalOpacity.map { _ in [.setWindowAlpha(windowID: windowID, alpha: state.policy.dragOpacity)] } ?? []
        return teardown + restoreEffects + transparency + dragPreviewEffects(for: session, spanning: spanning, state: state)
    }

    private static func updateDrag(_ event: DragHoverEvent, spanning: Bool, state: inout DesktopState) -> [DesktopEffect] {
        guard case .dragging(let current) = state.interactionMode, event.windowID == nil || event.windowID == current.windowID else { return [] }
        let updated = updatedDrag(current, event: event, spanning: spanning, state: state)
        let stashEffects = transitionStashHover(from: current.hoveredStashWindowID, to: updated.hoveredStashWindowID, state: &state)
        let geometry = applyDragGeometry(current, cursor: event.cursor, history: .skip, state: &state)
        state.interactionMode = .dragging(updated)
        return stashEffects + geometry + dragPreviewEffects(for: updated, spanning: spanning, state: state)
    }

    private static func updatedDrag(_ current: DragSession, event: DragHoverEvent, spanning: Bool, state: DesktopState) -> DragSession {
        let display = state.display(containing: event.cursor)
        let moving = current.dragKind == .move
        let zone = resolveDragZonePreview(
            event: event,
            spanning: spanning,
            anchor: current.anchorZoneIndex,
            anchorDisplayID: current.anchorDisplayID,
            state: state,
        )
        let stashID = moving ? StashTransitions.hoveredStashedWindow(at: event.cursor, state: state) : nil
        return current.with { session in
            session.currentCursor = event.cursor
            session.velocity = event.velocity
            session.activeDisplayID = moving ? event.snapPreview?.displayID ?? display?.id ?? current.activeDisplayID : current.activeDisplayID
            session.snapPreview = moving ? event.snapPreview : nil
            session.zonePreview = moving ? zone : nil
            session.anchorZoneIndex = current.anchorZoneIndex ?? zone?.zoneIndices.first
            session.anchorDisplayID = current.anchorDisplayID ?? (zone != nil ? display?.id : nil)
            session.dropZone = moving ? event.dropZone : nil
            session.hoveredStashWindowID = stashID == current.windowID ? nil : stashID
        }
    }

    private static func commitDrag(_ event: DragHoverEvent, spanning: Bool, state: inout DesktopState) -> [DesktopEffect] {
        guard case .dragging(let current) = state.interactionMode, event.windowID == nil || event.windowID == current.windowID else { return [] }
        let session = updatedDrag(current, event: event, spanning: spanning, state: state)
        state.interactionMode = .idle
        let cleanup = restoreDragOpacityEffects(for: session) + [.hideZonePreview]
        let stashEffects = transitionStashHover(from: current.hoveredStashWindowID, to: session.hoveredStashWindowID, state: &state)
        guard let window = state.windows[session.windowID] else { return cleanup + stashEffects }
        let geometryHistory: FrameHistoryPolicy =
            switch current.dragKind {
                case .move: .recordFrom([current.windowID: current.originFrame])
                case .resize: .recordFrom(current.cooperativeResizeFrames)
            }
        let commit: [DesktopEffect] =
            switch (session.dragKind, session.hoveredStashWindowID, session.zonePreview, session.snapPreview, session.dropZone) {
                case (.resize, _, _, _, _):
                    applyDragGeometry(current, cursor: event.cursor, history: geometryHistory, state: &state)
                case (.move, let stashedID?, _, _, _):
                    StashTransitions.handleDrop(windowID: window.id, ontoWindowID: stashedID, state: &state)
                case (.move, nil, let zone?, _, _) where spanning:
                    commitDragZone(zone, for: window, state: &state)
                case (.move, nil, _, _, let drop?):
                    TilingTransitions.applyDropZone(drop, draggedWindowID: window.id, cursor: event.cursor, state: &state)
                case (.move, nil, let zone?, _, nil):
                    commitDragZone(zone, for: window, state: &state)
                case (.move, nil, nil, let snap?, nil):
                    commitSnap(snap, for: window, state: &state)
                case (.move, nil, nil, nil, nil):
                    applyDragGeometry(current, cursor: event.cursor, history: geometryHistory, state: &state)
            }
        return cleanup + stashEffects + commit
    }

    static func cancelDrag(state: inout DesktopState) -> [DesktopEffect] {
        guard case .dragging(let session) = state.interactionMode else { return [] }
        state.interactionMode = .idle
        let hideStash = transitionStashHover(from: session.hoveredStashWindowID, to: nil, state: &state)
        recordCancelledDrag(session, state: &state)
        return restoreDragOpacityEffects(for: session) + hideStash + [.hideZonePreview]
    }

    private static func restoreDragOpacityEffects(for session: DragSession) -> [DesktopEffect] {
        session.originalOpacity.map { alpha in [.setWindowAlpha(windowID: session.windowID, alpha: alpha)] } ?? []
    }

    private static func transitionStashHover(from previous: CGWindowID?, to next: CGWindowID?, state: inout DesktopState) -> [DesktopEffect] {
        guard previous != next else { return [] }
        return (previous.map { StashTransitions.hideWindow($0, state: &state) } ?? [])
            + (next.map { StashTransitions.revealWindow($0, state: &state) } ?? [])
    }

    // --- [COOPERATIVE_RESIZE]

    public static func applyCooperativeResize(windowID: CGWindowID, proposedFrame: CGRect, state: inout DesktopState) -> [DesktopEffect] {
        guard let anchor = state.windows[windowID], let display = state.display(for: anchor) else { return [] }
        let origins = cooperativeFrames(around: anchor, state: state)
        let solved = resizeFrames(windowID: windowID, proposed: proposedFrame, origins: origins, display: display, policy: state.policy)
        return commitBatchFrames(solved.filter { id, frame in origins[id] != frame }, display: display, history: .record, state: &state)
    }

    private static func cooperativeFrames(around anchor: WindowSnapshot, state: DesktopState) -> [CGWindowID: CGRect] {
        state.windows.filter { id, window in
            window.spaceID == anchor.spaceID && window.displayID == anchor.displayID
                && !window.isMinimized && !window.isHidden && !window.isFullscreen
                && state.stash.entries[id] == nil
        }.mapValues(\.frame)
    }

    private static func resizeFrames(
        windowID: CGWindowID,
        proposed: CGRect,
        origins: [CGWindowID: CGRect],
        display: DisplayFrame,
        policy: DesktopPolicy,
    ) -> [CGWindowID: CGRect] {
        CooperativeResizeSolver.resize(
            anchorID: windowID,
            to: proposed,
            among: origins,
            in: display.paddedBounds(using: policy.padding),
            tolerance: policy.cooperativeResizeTolerance,
            minSize: policy.minimumWindowSize,
        )
    }

    private static func dragResizeFrames(
        _ session: DragSession,
        edges: Set<LayoutEdge>,
        cursor: CGPoint,
        on display: DisplayFrame,
        policy: DesktopPolicy,
    ) -> [CGWindowID: CGRect] {
        let displacement = CGVector(dx: cursor.x - session.originCursor.x, dy: cursor.y - session.originCursor.y)
        guard
            let placement = WindowPlacement.resolve(
                .resize(edges: edges, delta: displacement, pinThreshold: 0),
                in: display.paddedBounds(using: policy.padding),
                currentFrame: session.originFrame,
                minimumSize: policy.minimumWindowSize,
            )
        else { return [:] }
        return resizeFrames(
            windowID: session.windowID,
            proposed: placement.frame,
            origins: session.cooperativeResizeFrames,
            display: display,
            policy: policy,
        )
    }

    private static func applyDragGeometry(
        _ session: DragSession,
        cursor: CGPoint,
        history: FrameHistoryPolicy,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        switch session.dragKind {
            case .move:
                guard session.isModifierDrag, let window = state.windows[session.windowID] else { return [] }
                let frame = session.originFrame.offsetBy(dx: cursor.x - session.originCursor.x, dy: cursor.y - session.originCursor.y)
                guard let display = DisplayFrame.greatestOverlap(for: frame, in: state.displays) ?? state.display(for: window) else { return [] }
                let frames = changedDuringDrag([window.id: frame], history: history, state: state)
                return commitBatchFrames(frames, display: display, history: history, state: &state)
            case .resize(let edges):
                guard let id = session.activeDisplayID, let display = state.display(id: id), state.windows[session.windowID] != nil else { return [] }
                let current = dragResizeFrames(session, edges: edges, cursor: cursor, on: display, policy: state.policy)
                let previous = dragResizeFrames(session, edges: edges, cursor: session.currentCursor, on: display, policy: state.policy)
                let affected = current.filter { id, frame in
                    frame != session.cooperativeResizeFrames[id] || previous[id] != session.cooperativeResizeFrames[id]
                }
                let frames = changedDuringDrag(affected, history: history, state: state)
                return commitBatchFrames(frames, display: display, history: history, state: &state)
        }
    }

    private static func changedDuringDrag(_ frames: [CGWindowID: CGRect], history: FrameHistoryPolicy, state: DesktopState) -> [CGWindowID: CGRect] {
        switch history {
            case .skip: frames.filter { id, frame in state.windows[id]?.frame != frame }
            case .record, .recordFrom: frames
        }
    }

    private static func recordCancelledDrag(_ session: DragSession, state: inout DesktopState) {
        guard let anchor = state.windows[session.windowID], let display = state.display(for: anchor) else { return }
        let previous: [CGWindowID: CGRect] =
            switch (session.dragKind, session.isModifierDrag) {
                case (.move, true):
                    [anchor.id: session.originFrame]
                case (.move, false):
                    [:]
                case (.resize(let edges), _):
                    resizeOriginsChangedDuringDrag(session, edges: edges, on: display, policy: state.policy)
            }
        state.ledger = previous.reduce(state.ledger) { ledger, entry in
            guard let window = state.windows[entry.key], window.frame != entry.value else { return ledger }
            return ledger.recording(window.frame, previousFrame: entry.value, for: window.id, in: display)
        }
    }

    private static func resizeOriginsChangedDuringDrag(
        _ session: DragSession,
        edges: Set<LayoutEdge>,
        on display: DisplayFrame,
        policy: DesktopPolicy,
    ) -> [CGWindowID: CGRect] {
        let solved = dragResizeFrames(session, edges: edges, cursor: session.currentCursor, on: display, policy: policy)
        return session.cooperativeResizeFrames.filter { id, frame in solved[id].map { $0 != frame } ?? false }
    }

    // --- [PREVIEWS]

    private static func resolveDragZonePreview(
        event: DragHoverEvent,
        spanning: Bool,
        anchor: Int?,
        anchorDisplayID: UInt32?,
        state: DesktopState,
    ) -> ZonePreview? {
        guard event.dragKind == .move else { return nil }
        guard spanning else { return event.zonePreview }
        guard let display = state.display(containing: event.cursor),
            let layout = state.zones.layout(for: state.surfaceKey(for: display)),
            let hovered = layout.selectZone(at: event.cursor, in: display.usableBounds) ?? event.zonePreview?.zoneIndices.last
        else { return event.zonePreview }

        if let anchor, let anchorDisplayID, anchorDisplayID != display.id,
            let anchorDisplay = state.display(id: anchorDisplayID),
            let anchorLayout = state.zones.layout(for: state.surfaceKey(for: anchorDisplay)),
            let frame = ZoneLayout.combinedZonesRect(across: [
                (layout: anchorLayout, bounds: anchorDisplay.usableBounds, indices: [anchor]),
                (layout: layout, bounds: display.usableBounds, indices: [hovered]),
            ])
        {
            return ZonePreview(layoutID: layout.id, zoneIndices: [anchor, hovered], frame: frame)
        }
        let indices = anchor.map { layout.combinedZoneRange(from: $0, to: hovered, in: display.usableBounds) } ?? [hovered]
        return layout.combinedZonesRect(indices, in: display.usableBounds).map { frame in
            ZonePreview(layoutID: layout.id, zoneIndices: indices, frame: frame)
        } ?? event.zonePreview
    }

    private static func dragPreviewEffects(for session: DragSession, spanning: Bool, state: DesktopState) -> [DesktopEffect] {
        guard session.dragKind == .move, spanning || session.dropZone == nil, session.hoveredStashWindowID == nil else {
            return [.hideZonePreview]
        }
        let preview: ZonePreviewSnapshot? =
            switch (session.zonePreview, session.snapPreview) {
                case (let zone?, _):
                    zonePreviewSnapshot(zone, cursor: session.currentCursor, state: state)
                case (nil, let snap?):
                    state.display(id: snap.displayID).flatMap { display in
                        state.windows[session.windowID].flatMap { window in
                            resolveActionFrame(snap.action, for: window, on: display, in: state).map { frame in
                                ZonePreviewSnapshot(displayID: display.id, canvasBounds: display.bounds, zoneRects: [frame], activeIndices: [0])
                            }
                        }
                    }
                case (nil, nil):
                    nil
            }
        return preview.map { [.presentZonePreview(snapshot: $0, cursor: session.currentCursor)] } ?? [.hideZonePreview]
    }

    private static func zonePreviewSnapshot(_ zone: ZonePreview, cursor: CGPoint, state: DesktopState) -> ZonePreviewSnapshot? {
        guard let display = DisplayFrame.greatestOverlap(for: zone.frame, in: state.displays) ?? state.display(containing: cursor) else { return nil }
        let spansMonitors = !display.bounds.contains(zone.frame)
        let rects =
            spansMonitors
            ? state.displays.map { other in other.bounds.intersection(zone.frame) }.filter(DisplayFrame.isUsableRect)
            : state.zones.layouts[zone.layoutID]?.resolvedZoneRects(in: display.usableBounds) ?? [zone.frame]
        let indices = spansMonitors ? Set(rects.indices) : Set(zone.zoneIndices)
        return ZonePreviewSnapshot(
            displayID: display.id,
            canvasBounds: spansMonitors ? display.bounds.union(zone.frame) : display.bounds,
            zoneRects: rects,
            activeIndices: indices,
            spannedIndices: zone.zoneIndices.count > 1 ? indices : [],
        )
    }

    private static func commitDragZone(_ zone: ZonePreview, for window: WindowSnapshot, state: inout DesktopState) -> [DesktopEffect] {
        guard let display = DisplayFrame.greatestOverlap(for: zone.frame, in: state.displays) else { return [] }
        return display.bounds.contains(zone.frame)
            ? ZoneTransitions.commitZonePreview(zone, for: window, state: &state)
            : commitWindowFrame(zone.frame, for: window, display: display, lane: .ordinary, state: &state, spaceID: state.activeSpaceByDisplay[display.uuid])
    }

    private static func commitSnap(_ snap: EdgeSnapState<UInt32>, for window: WindowSnapshot, state: inout DesktopState) -> [DesktopEffect] {
        guard let display = state.display(id: snap.displayID) ?? state.display(for: window),
            let frame = resolveActionFrame(snap.action, for: window, on: display, in: state)
        else { return [] }
        return commitWindowFrame(frame, for: window, display: display, lane: .ordinary, state: &state, spaceID: state.activeSpaceByDisplay[display.uuid])
    }
}
