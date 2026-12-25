internal import Algorithms
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [SNAPPING]

    func zoneSelection(_ command: WindowCommand, on display: Display) -> (indices: [Int], frame: CGRect)? {
        zoneFrame(on: display) { layout in
            switch command {
            case .zone(let index): [index]
            case .zoneSpan(let start, let end): layout.combinedZoneRange(from: start, to: end, in: display.usableBounds)
            case .place, .custom, .cycle, .snapEdge, .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout, .tileAll, .cascadeAll, .stripMove,
                .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel, .switcherMove, .switcherAction, .switcherOpen, .editZones, .zones, .workspace, .display, .space, .system,
                .stash, .unstash, .undo, .initial, .paired:
                nil
            }
        }
    }

    mutating func snap(_ window: WindowSnapshot, into zoned: (indices: [Int], frame: CGRect), on display: Display) -> [DesktopEffect] {
        let surface = surfaceKey(for: display)
        let slot = zoned.indices.first.map { zone in ZoneSlotKey(surface: surface, zoneIndex: zone) }
        let joined = slot.map { slot in [slot: zoneTabs[slot, default: InZoneTabGroup(windowIDs: [])].adding(window.id)] } ?? [:]
        zones = zones.remembering(zoned.indices, for: AppZoneKey(bundleID: window.bundleID, surface: surface, role: window.role, subrole: window.subrole))
        zoneTabs = zoneTabs.compactMapValues { group in group.retaining { id in id != window.id } }.merging(joined) { _, joined in joined }
        return commitFrames([window.id: zoned.frame], on: display)
    }

    mutating func placeNewWindow(_ id: WindowSnapshot.ID) -> [DesktopEffect] {
        windows[id].flatMap { (window: WindowSnapshot) -> [DesktopEffect]? in
            let relocation = (policy.openWindowOnActiveMonitor ? activeDisplay : nil).flatMap { display in display.id == window.displayID ? nil : display }
            let zoned = (relocation ?? display(for: window)).flatMap { display -> [DesktopEffect]? in
                zoneFrame(on: display) { _ in rememberedZones(for: window, on: surfaceKey(for: display)) }.map { zoned in snap(window, into: zoned, on: display) }
            }
            return zoned
                ?? relocation.flatMap { display in
                    WindowPlacement(PlacementPreset.center.action, in: display.usableBounds, current: window.frame, minimumSize: policy.minimumWindowSize).map { centered in
                        place(window.id, at: centered, on: display)
                    }
                }
        } ?? []
    }

    func rememberedZones(for window: WindowSnapshot, on surface: ZoneSurfaceKey) -> [Int]? {
        zones.appMemory[AppZoneKey(bundleID: window.bundleID, surface: surface, role: window.role, subrole: window.subrole)] ?? zones.appMemory[AppZoneKey(bundleID: window.bundleID, surface: surface)]
    }

    private func zoneFrame(on display: Display, selecting select: (ZoneLayout) -> [Int]?) -> (indices: [Int], frame: CGRect)? {
        zones.layout(for: surfaceKey(for: display)).flatMap { layout in
            select(layout).flatMap { indices in layout.combinedZonesRect(indices, in: display.usableBounds).map { frame in (indices, frame) } }
        }
    }

    // --- [LAYOUTS]

    mutating func assignZoneLayout(_ layout: ZoneLayout, to surface: ZoneSurfaceKey, announcing subtitle: String = String(localized: "Zone layout applied", bundle: .module)) -> [DesktopEffect] {
        zones = zones.registering(layout).assigning(layout.id, to: surface)
        interactionMode = interactionMode[case: \.zoneEditing]?.surface == surface ? .idle : interactionMode
        return [.flashToast(title: layout.name, subtitle: subtitle, displayID: display(uuid: surface.displayUUID)?.id ?? activeDisplayID)]
    }

    mutating func switchZoneLayout(hotkey: Int, on displayID: Display.ID?) -> [DesktopEffect] {
        switch (zones.layout(forQuickHotkey: hotkey), displayID.flatMap { id in display(id: id) } ?? activeDisplay) {
        case (let layout?, let display?): assignZoneLayout(layout, to: surfaceKey(for: display), announcing: String(localized: "Quick layout \(hotkey)", bundle: .module))
        case (nil, _), (_, nil): []
        }
    }

    // --- [TABS]

    mutating func cycleZoneTab(on surface: ZoneSurfaceKey, zone: Int, order: SortOrder) -> [DesktopEffect] {
        let slot = ZoneSlotKey(surface: surface, zoneIndex: zone)
        zoneTabs[slot] = zoneTabs[slot]?.retaining { id in windows[id]?.isVisible == true }?.cycling(order)
        return focus(zoneTabs[slot]?.activeWindowID)
    }

    mutating func selectTab(_ member: WindowSnapshot, in key: LogicalWorkspaceKey) -> [DesktopEffect] {
        switch (windows[member.id], projection(for: key)) {
        case (let live?, let shown?) where isWorkspaceVisible(key) && live.isVisible && live.pid == member.pid && live.creationRank == member.creationRank:
            switch (shown.backgroundTabs[member.id], zoneTabs.first { slot, group in slot.surface == key.surface && group.windowIDs.contains(member.id) }?.key) {
            case (.some, _): return cancelStripSwipe() + selectLayoutMember(member.id)
            case (nil, let slot?) where shown.floatingFrames[member.id] != nil:
                zoneTabs[slot] = zoneTabs[slot]?.adding(member.id)
                return cancelStripSwipe() + focus(member.id)
            default: return []
            }
        default: return []
        }
    }

    // --- [EDITOR]

    mutating func beginZoneEditing(_ surface: ZoneSurfaceKey) -> [DesktopEffect] {
        (display(uuid: surface.displayUUID) ?? activeDisplay).map { display in
            let teardown = exitInteractionMode()
            interactionMode = .zoneEditing(
                ZoneEditState(
                    surface: surface, displayID: display.id, displayBounds: display.bounds,
                    layout: zones.layout(for: surface) ?? ZoneLayout(name: String(localized: "Custom Grid", bundle: .module), kind: .columns(count: 2), spacing: policy.padding.windowGap)))
            return teardown
        } ?? []
    }

    // --- [DISPLAY_CHANGES]

    mutating func updateDisplays(_ next: [Display], active: Display.ID?, spaces: [UUID: Tagged<Space, UInt64>], managed: OrderedSet<ZoneSurfaceKey> = []) -> [DesktopEffect] {
        managedSurfaces = managed
        let previous = displays.keyed(by: \.id)
        displays = next
        activeDisplayID = active ?? next.first(where: \.isMain)?.id ?? next.first?.id
        activeSpaceByDisplay = spaces
        let unstashed = restoreDeferredStash()
        let repositioned =
            (policy.repositionOnDisplayChange ? activeDisplay : nil).map { (fallback: Display) -> [DesktopEffect] in
                let moved: [FrameWriteRequest?] = projectedWindows { window in !layoutParkedWindows.contains(window.id) }.sorted { lhs, rhs in lhs.id < rhs.id }.map { window in
                    switch stash[id: window.id] {
                    case let stashed?: reanchor(stashed, display: successorDisplay(of: stashed.displayID, after: previous) ?? fallback)
                    case nil: relocate(window, to: successorDisplay(of: window.displayID, after: previous) ?? fallback, after: previous)
                    }
                }
                return written(moved)
            } ?? []
        let activated = completeWorkspaceActivation()
        return unstashed + repositioned + activated.effects + reconcileVisibleWorkspaces(excluding: activated.surface)
    }

    private mutating func relocate(_ window: WindowSnapshot, to display: Display, after previous: [Display.ID: Display]) -> FrameWriteRequest? {
        let fitted: CGRect? =
            switch (zoneFrame(on: display, selecting: { _ in rememberedZones(for: window, on: surfaceKey(for: display)) }), previous[window.displayID]) {
            case (let zoned?, _): zoned.frame
            case (nil, let prior?) where prior.bounds != display.bounds || prior.usableBounds != display.usableBounds:
                WindowPlacement(.proportional(from: prior.usableBounds), in: display.usableBounds, current: window.frame, minimumSize: policy.minimumWindowSize)?.frame
            case (nil, _) where !previous.values.contains(where: { prior in prior.uuid == display.uuid }) || !display.bounds.intersects(window.frame):
                window.frame.clamped(to: display.usableBounds, minSize: policy.minimumWindowSize)
            case (nil, _): nil
            }
        return move(window.id, to: fitted ?? window.frame, on: display)
    }

    private mutating func reanchor(_ stashed: StashedWindow<WindowSnapshot.ID>, display source: Display) -> FrameWriteRequest? {
        let display = displays.outermost(toward: stashed.edge, from: source.id) ?? source
        let restored = stashed.restoredFrame.clamped(to: display.usableBounds, minSize: policy.minimumWindowSize)
        stash[id: stashed.id]?.displayID = display.id
        stash[id: stashed.id]?.restoredFrame = restored
        return park(stashed.id, animates: false)
    }

    private func successorDisplay(of id: Display.ID, after previous: [Display.ID: Display]) -> Display? { previous[id].flatMap { prior in display(uuid: prior.uuid) } ?? display(id: id) }
}
