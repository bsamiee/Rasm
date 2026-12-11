public import CoreGraphics
public import Foundation
public import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ZoneTransitions: Sendable {
    // --- [SNAPPING]

    public static func snapWindow(
        target: WindowTarget,
        zoneIndices: [Int],
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            !zoneIndices.isEmpty,
            let window = state.resolveWindow(for: target),
            let display = state.display(for: window)
        else { return [] }
        let surface = state.surfaceKey(for: display)
        guard
            let layout = state.zones.layout(for: surface),
            let frame = layout.combinedZonesRect(zoneIndices, in: display.usableBounds)
        else { return [] }

        return commitZoneSnap(
            frame: frame,
            zoneIndices: zoneIndices,
            for: window,
            display: display,
            surface: surface,
            state: &state,
        )
    }

    public static func snapWindowRange(
        target: WindowTarget,
        start: Int,
        end: Int,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target), let display = state.display(for: window) else {
            return []
        }
        let surface = state.surfaceKey(for: display)
        guard let layout = state.zones.layout(for: surface) else { return [] }
        let indices = layout.combinedZoneRange(from: start, to: end, in: display.usableBounds)
        return snapWindow(target: .window(id: window.id), zoneIndices: indices, state: &state)
    }

    public static func commitZonePreview(
        _ preview: ZonePreview,
        for window: WindowSnapshot,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let display = DisplayFrame.greatestOverlap(for: preview.frame, in: state.displays) ?? state.display(for: window) else {
            return []
        }
        let surface = state.surfaceKey(for: display)
        return commitZoneSnap(
            frame: preview.frame,
            zoneIndices: preview.zoneIndices,
            for: window,
            display: display,
            surface: surface,
            state: &state,
        )
    }

    // --- [LAYOUT_ASSIGNMENT_AND_HOTKEYS]

    public static func assignLayout(
        _ layout: ZoneLayout,
        to surface: ZoneSurfaceKey,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        state.zones = state.zones.registering(layout).assigning(layout.id, to: surface)
        let displayID = state.display(uuid: surface.displayUUID)?.id ?? state.activeDisplayID
        return [
            .flashToast(
                title: layout.name,
                subtitle: "Zone layout applied",
                displayID: displayID,
                duration: state.policy.flashDuration,
            )
        ]
    }

    public static func quickSwitchLayout(
        hotkey: Int,
        displayID: UInt32?,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            (0...9).contains(hotkey),
            let layout = state.zones.layout(forQuickHotkey: hotkey),
            let display = displayID.flatMap({ id in state.display(id: id) }) ?? state.activeDisplay
        else { return [] }
        let surface = state.surfaceKey(for: display)
        state.zones = state.zones.assigning(layout.id, to: surface)
        return [
            .flashToast(
                title: layout.name,
                subtitle: "Quick layout \(hotkey)",
                displayID: display.id,
                duration: state.policy.flashDuration,
            )
        ]
    }

    // --- [NEW_WINDOW_AND_DISPLAY_CHANGE]

    public static func applyNewWindowPolicies(
        for windowID: CGWindowID,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            let window = state.windows[windowID],
            let display = (state.policy.openWindowOnActiveMonitor ? state.activeDisplay : nil) ?? state.display(for: window)
        else { return [] }
        let surface = state.surfaceKey(for: display)
        let targetSpaceID = state.activeSpaceByDisplay[display.uuid]

        if let rememberedZones = rememberedZones(for: window, on: surface, in: state),
            let layout = state.zones.layout(for: surface),
            let frame = layout.combinedZonesRect(rememberedZones, in: display.usableBounds)
        {
            return commitZoneSnap(
                frame: frame,
                zoneIndices: rememberedZones,
                for: window,
                display: display,
                surface: surface,
                state: &state,
            )
        }

        if state.policy.openWindowOnActiveMonitor, window.displayID != display.id,
            let centered = WindowPlacement.resolve(
                .center(mode: .geometric),
                in: display.usableBounds,
                currentFrame: window.frame,
                padding: state.placementPadding,
                minimumSize: state.policy.minimumWindowSize,
            )
        {
            return PlacementTransitions.commitWindowFrame(
                centered.frame,
                for: window,
                display: display,
                lane: .ordinary,
                state: &state,
                spaceID: targetSpaceID,
            )
        }
        return []
    }

    public static func handleDisplaysChanged(
        displays: [DisplayFrame],
        activeDisplayID: UInt32?,
        spacesByDisplay: [UUID: UInt64],
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let previousByID = Dictionary(uniqueKeysWithValues: state.displays.map { display in (display.id, display) })
        let previousByUUID = Dictionary(uniqueKeysWithValues: state.displays.map { display in (display.uuid, display) })
        state.displays = displays
        state.activeDisplayID = activeDisplayID ?? displays.first(where: \.isMain)?.id ?? displays.first?.id
        state.activeSpaceByDisplay = spacesByDisplay

        guard state.policy.repositionOnDisplayChange, !displays.isEmpty else { return [] }
        let fallbackDisplay = state.activeDisplay ?? displays[0]

        let requests: [FrameWriteRequest] = state.windows.keys.sorted().compactMap { windowID in
            repositionWindowOnDisplayChange(
                windowID,
                previousByID: previousByID,
                previousByUUID: previousByUUID,
                fallbackDisplay: fallbackDisplay,
                state: &state,
            )
        }
        let managedSpaceEffects = Set(spacesByDisplay.values).sorted().flatMap { spaceID -> [DesktopEffect] in
            state.layoutMode(for: spaceID) == .float ? [] : TilingTransitions.reconcileSpace(spaceID, state: &state)
        }
        let borderEffect = state.focusBorderEffects(affecting: Set(requests.map(\.windowID)))
        return (requests.isEmpty ? [] : [.writeFrames(requests)]) + borderEffect + managedSpaceEffects
    }

    // --- [IN_ZONE_TABBING]

    public static func cycleZoneTab(
        surface: ZoneSurfaceKey,
        zoneIndex: Int,
        forward: Bool,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let key = ZoneSlotKey(surface: surface, zoneIndex: zoneIndex)
        guard let group = state.zoneTabs[key] else { return [] }
        let visibleIDs = group.windowIDs.filter { id in
            guard let window = state.windows[id] else { return false }
            return !window.isMinimized && !window.isHidden
        }
        guard !visibleIDs.isEmpty else {
            state.zoneTabs.removeValue(forKey: key)
            return []
        }
        let activeID = group.windowIDs.indices.contains(group.activeIndex) ? group.windowIDs[group.activeIndex] : visibleIDs[0]
        let prunedIndex = visibleIDs.firstIndex(of: activeID) ?? 0
        let prunedGroup = InZoneTabGroup(windowIDs: visibleIDs, activeIndex: prunedIndex)
        let cycled = prunedGroup.cycling(forward: forward)
        state.zoneTabs[key] = cycled.group
        guard let nextWindowID = cycled.activeWindowID, let window = state.windows[nextWindowID] else {
            return []
        }
        return PlacementTransitions.focusWindow(window, state: &state)
    }

    // --- [ZONE_EDITOR_MODE]

    public static func beginEditing(surface: ZoneSurfaceKey, state: inout DesktopState) -> [DesktopEffect] {
        guard let display = state.display(uuid: surface.displayUUID) ?? state.activeDisplay else {
            return []
        }
        let existing =
            state.zones.layout(for: surface)
            ?? ZoneLayout(name: "Custom Grid", kind: .columns(count: 2, spacing: state.policy.padding.windowGap))
        let teardown = PlacementTransitions.exitCurrentMode(state: &state)
        let editState = ZoneEditState(
            surface: surface,
            displayID: display.id,
            displayBounds: display.bounds,
            layout: existing,
        )
        state.interactionMode = .zoneEditing(editState)
        return teardown + [.presentZoneEditor(editState)]
    }

    public static func updateEditing(
        layout: ZoneLayout,
        selectedIndices: Set<Int>,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard case .zoneEditing(let current) = state.interactionMode else { return [] }
        let updated = ZoneEditState(
            surface: current.surface,
            displayID: current.displayID,
            displayBounds: current.displayBounds,
            layout: layout,
            selectedZoneIndices: selectedIndices,
        )
        state.interactionMode = .zoneEditing(updated)
        return [.presentZoneEditor(updated)]
    }

    public static func commitEditing(state: inout DesktopState) -> [DesktopEffect] {
        guard case .zoneEditing(let current) = state.interactionMode else { return [] }
        state.interactionMode = .idle
        return [.hideZoneEditor] + assignLayout(current.layout, to: current.surface, state: &state)
    }

    public static func cancelEditing(state: inout DesktopState) -> [DesktopEffect] {
        guard case .zoneEditing = state.interactionMode else { return [] }
        state.interactionMode = .idle
        return [.hideZoneEditor]
    }

    // --- [ZONE_REPOSITIONING]

    static func rememberedZones(
        for window: WindowSnapshot,
        on surface: ZoneSurfaceKey,
        in state: DesktopState,
    ) -> [Int]? {
        let appKey = AppZoneKey(bundleID: window.bundleID, surface: surface, role: window.role, subrole: window.subrole)
        let fallbackKey = AppZoneKey(bundleID: window.bundleID, surface: surface)
        return state.zones.appMemory[appKey] ?? state.zones.appMemory[fallbackKey]
    }

    private static func repositionWindowOnDisplayChange(
        _ windowID: CGWindowID,
        previousByID: [UInt32: DisplayFrame],
        previousByUUID: [UUID: DisplayFrame],
        fallbackDisplay: DisplayFrame,
        state: inout DesktopState,
    ) -> FrameWriteRequest? {
        guard let window = state.windows[windowID], !window.isMinimized, !window.isHidden else {
            return nil
        }
        if let stashEntry = state.stash.entries[windowID] {
            return reanchorStashedWindow(
                window,
                entry: stashEntry,
                previousByID: previousByID,
                fallbackDisplay: fallbackDisplay,
                state: &state,
            )
        }
        let previousDisplay = previousByID[window.displayID]
        let targetDisplay =
            previousDisplay.flatMap { prior in state.display(uuid: prior.uuid) }
            ?? state.display(id: window.displayID)
            ?? fallbackDisplay
        let surface = state.surfaceKey(for: targetDisplay)
        let zoneFrame = rememberedZones(for: window, on: surface, in: state).flatMap { indices in
            state.zones.layout(for: surface)?.combinedZonesRect(indices, in: targetDisplay.usableBounds)
        }
        let resolvedFrame: CGRect? =
            switch (zoneFrame, previousDisplay) {
                case (let frame?, _):
                    frame
                case (nil, let previous?)
                where previous.bounds != targetDisplay.bounds || previous.usableBounds != targetDisplay.usableBounds:
                    WindowPlacement.resolve(
                        .proportional(from: previous.usableBounds, to: targetDisplay.usableBounds),
                        in: targetDisplay.usableBounds,
                        currentFrame: window.frame,
                        padding: .zero,
                        minimumSize: state.policy.minimumWindowSize,
                    )?.frame
                case (nil, _) where previousByUUID[targetDisplay.uuid] == nil || !targetDisplay.bounds.intersects(window.frame):
                    DisplayFrame.clampedRect(window.frame, to: targetDisplay.usableBounds, minSize: state.policy.minimumWindowSize)
                case (nil, _):
                    nil
            }
        let frame = resolvedFrame ?? window.frame
        guard frame != window.frame || window.displayID != targetDisplay.id else { return nil }
        let targetSpaceID = previousDisplay?.uuid != targetDisplay.uuid ? state.activeSpaceByDisplay[targetDisplay.uuid] : nil
        state.ledger = state.ledger.retargetingScreen(for: windowID, to: targetDisplay)
        state.windows[windowID] = window.with { next in
            next.frame = frame
            next.displayID = targetDisplay.id
            next.spaceID = targetSpaceID ?? next.spaceID
        }
        return frame == window.frame ? nil : FrameWriteRequest(windowID: windowID, pid: window.pid, targetFrame: frame, lane: .ordinary)
    }

    private static func commitZoneSnap(
        frame: CGRect,
        zoneIndices: [Int],
        for window: WindowSnapshot,
        display: DisplayFrame,
        surface: ZoneSurfaceKey,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let appKey = AppZoneKey(bundleID: window.bundleID, surface: surface, role: window.role, subrole: window.subrole)
        state.zones = state.zones.remembering(zoneIndices, for: appKey)
        if let primaryZone = zoneIndices.first {
            let slotKey = ZoneSlotKey(surface: surface, zoneIndex: primaryZone)
            let existingTarget = state.zoneTabs[slotKey] ?? InZoneTabGroup(windowIDs: [])
            state.zoneTabs = state.zoneTabs.compactMapValues { group in group.removing(window.id) }
            state.zoneTabs[slotKey] = existingTarget.adding(window.id)
        }
        let targetSpace = surface.spaceID != 0 ? surface.spaceID : nil
        return PlacementTransitions.commitWindowFrame(
            frame,
            for: window,
            display: display,
            lane: .ordinary,
            state: &state,
            spaceID: targetSpace,
        )
    }

    private static func reanchorStashedWindow(
        _ window: WindowSnapshot,
        entry: StashEntry<CGWindowID>,
        previousByID: [UInt32: DisplayFrame],
        fallbackDisplay: DisplayFrame,
        state: inout DesktopState,
    ) -> FrameWriteRequest? {
        let source =
            previousByID[entry.displayID].flatMap { prior in state.display(uuid: prior.uuid) }
            ?? state.display(id: entry.displayID)
            ?? fallbackDisplay
        let targetDisplay = DisplayFrame.outerEdgeDisplay(for: entry.edge.rectEdge, from: source.id, in: state.displays) ?? source
        let remappedRestored = DisplayFrame.clampedRect(
            entry.restoredFrame,
            to: targetDisplay.usableBounds,
            minSize: state.policy.minimumWindowSize,
        )
        state.stash = state.stash.reanchoring(window.id, to: targetDisplay, frame: remappedRestored)
        guard
            let stashedFrame = state.stash.stashedFrame(
                for: window.id,
                in: targetDisplay.usableBounds,
                policy: state.policy.stash.geometry,
            )
        else { return nil }
        state.windows[window.id] = window.with { next in
            next.frame = stashedFrame
            next.displayID = targetDisplay.id
        }
        return stashedFrame == window.frame ? nil : FrameWriteRequest(windowID: window.id, pid: window.pid, targetFrame: stashedFrame, lane: .park)
    }
}
