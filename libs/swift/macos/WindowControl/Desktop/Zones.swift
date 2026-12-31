internal import Algorithms
internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct ZoneEditState: Equatable, Sendable {
    let id: UUID
    let surface: ZoneSurfaceKey
    let display: Display
    let assigned: ZoneLayout?
    let layout: ZoneLayout
}

struct ZoneSlotKey: Hashable, Sendable {
    let surface: ZoneSurfaceKey
    let zoneIndex: Int
}

struct InZoneTabGroup: Equatable, Sendable {
    let windowIDs: [WindowSnapshot.ID]
    let activeIndex: Int

    init(windowIDs: [WindowSnapshot.ID], activeIndex: Int = 0) {
        self.windowIDs = windowIDs
        self.activeIndex = max(0, min(activeIndex, windowIDs.count - 1))
    }

    var activeWindowID: WindowSnapshot.ID? { windowIDs.dropFirst(activeIndex).first }

    func adding(_ windowID: WindowSnapshot.ID) -> Self {
        windowIDs.firstIndex(of: windowID).map { index in Self(windowIDs: windowIDs, activeIndex: index) } ?? Self(windowIDs: windowIDs + [windowID], activeIndex: windowIDs.count)
    }

    func retaining(where isRetained: (WindowSnapshot.ID) -> Bool) -> Self? {
        let retained = windowIDs.filter(isRetained)
        return retained.isEmpty ? nil : Self(windowIDs: retained, activeIndex: activeWindowID.flatMap(retained.firstIndex(of:)) ?? activeIndex)
    }

    func cycling(_ order: SortOrder) -> Self {
        let step =
            switch order {
            case .forward: 1
            case .reverse: windowIDs.count - 1
            }
        return Self(windowIDs: windowIDs, activeIndex: (activeIndex + step) % max(1, windowIDs.count))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [SNAPPING]

    func accepts(_ selection: ZonePreview.Selection) -> Bool {
        let display = display(id: selection.display.id)
        return display == selection.display && display.map(surfaceKey(for:)) == selection.surface && zones.layout(for: selection.surface) == selection.zones.layout
            && display?.usableBounds == selection.zones.bounds
    }

    func resolvedZones(on display: Display, in space: Tagged<Space, UInt64>? = nil) -> ZoneLayout.Resolved? {
        zones.layout(for: space.map { space in ZoneSurfaceKey(displayUUID: display.uuid, spaceID: space) } ?? surfaceKey(for: display))?.resolved(in: display.usableBounds)
    }

    func zoneSelection(_ placement: WindowCommand.Placement, on display: Display) -> (selection: ZonePreview.Selection, frame: CGRect)? {
        selectZones(on: display) { zones in
            switch placement {
            case .zone(let index): [index]
            case .zoneSpan(let start, let end): zones.combinedZoneRange(from: start, to: end)
            case .frame, .grid, .undo, .initial: []
            }
        }
    }

    private func selectZones(on display: Display, by select: (ZoneLayout.Resolved) -> [Int]) -> (selection: ZonePreview.Selection, frame: CGRect)? {
        resolvedZones(on: display).flatMap { zones in
            let indices = select(zones).uniqued().filter { index in zones.rects.indices.contains(index) && zones.rects[index].isFiniteNonEmpty }
            return zones.combinedZonesRect(indices).map { frame in (ZonePreview.Selection(display: display, surface: surfaceKey(for: display), zones: zones, indices: indices), frame) }
        }
    }

    mutating func snap(_ window: WindowSnapshot, into zoned: (selection: ZonePreview.Selection, frame: CGRect), on display: Display, history: FrameHistoryPolicy = .record) -> [DesktopEffect] {
        let writes = commitFrames([window.id: zoned.frame], on: display, history: history)
        (zones, zoneTabs) = writes.isEmpty ? joining(window, zoned.selection) : (zones, zoneTabs)
        managed[window.id, default: ManagedWindow()].pendingZones = writes.isEmpty ? nil : zoned.selection
        return writes
    }

    func joining(_ window: WindowSnapshot, _ selection: ZonePreview.Selection) -> (zones: ZoneStore, tabs: [ZoneSlotKey: InZoneTabGroup]) {
        let slot = selection.indices.first.map { zone in ZoneSlotKey(surface: selection.surface, zoneIndex: zone) }
        let joined = slot.map { slot in [slot: zoneTabs[slot, default: InZoneTabGroup(windowIDs: [])].adding(window.id)] } ?? [:]
        let remembered = window.bundleID.isEmpty ? zones : zones.remembering(selection.indices, for: appZone(of: window, on: selection.surface))
        return (remembered, zoneTabs.compactMapValues { group in group.retaining { id in id != window.id } }.merging(joined) { _, joined in joined })
    }

    private func appZone(of window: WindowSnapshot, on surface: ZoneSurfaceKey) -> AppZoneKey { AppZoneKey(bundleID: window.bundleID, surface: surface, role: window.role, subrole: window.subrole) }

    func rememberedZones(for window: WindowSnapshot, on display: Display) -> (selection: ZonePreview.Selection, frame: CGRect)? {
        let surface = surfaceKey(for: display)
        let keys = window.bundleID.isEmpty ? [] : [appZone(of: window, on: surface), AppZoneKey(bundleID: window.bundleID, surface: surface)]
        return keys.firstNonNil { key in zones.appMemory[key].flatMap { indices in selectZones(on: display) { _ in indices } } }
    }

    mutating func placeNewWindow(_ id: WindowSnapshot.ID) -> [DesktopEffect] {
        windows[id].flatMap { window -> [DesktopEffect]? in
            let relocation = (policy.openWindowOnActiveMonitor ? activeDisplay : nil).flatMap { display in display.id == window.displayID ? nil : display }
            let zoned = (relocation ?? display(for: window)).flatMap { display in rememberedZones(for: window, on: display).map { zoned in snap(window, into: zoned, on: display) } }
            return zoned
                ?? relocation.flatMap { display in
                    WindowPlacement(PlacementPreset.anchor(anchor: .center).action, in: display.usableBounds, current: window.frame, minimumSize: policy.minimumWindowSize).map { centered in
                        place(window.id, at: centered, on: display)
                    }
                }
        } ?? []
    }

    // --- [LAYOUTS]

    mutating func perform(_ command: ZoneCommand) -> [DesktopEffect] {
        switch command {
        case .edit(let surface): (surface ?? activeDisplay.map(surfaceKey(for:))).map { surface in beginZoneEditing(surface) } ?? []
        case .assign(let layout, let surface): assignZoneLayout(layout, to: surface)
        case .quickSwitch(let hotkey, let displayID): switchZoneLayout(hotkey: hotkey, on: displayID)
        case .cycleTab(let surface, let zoneIndex, let reverse): cycleZoneTab(on: surface, zone: zoneIndex, order: reverse ? .reverse : .forward)
        }
    }

    private mutating func assignZoneLayout(_ layout: ZoneLayout, to surface: ZoneSurfaceKey, announcing subtitle: String = String(localized: "Zone layout applied", bundle: .module)) -> [DesktopEffect]
    {
        zones = (zones.layouts[layout.id] == layout ? zones : zones.registering(layout)).assigning(layout.id, to: surface)
        let rects = resolvedRects(of: surface)
        zoneTabs = zoneTabs.filter { slot, _ in slot.surface != surface || rects.indices.contains(slot.zoneIndex) && rects[slot.zoneIndex].isFiniteNonEmpty }
        interactionMode = interactionMode[case: \.zoneEditing]?.surface == surface ? .idle : interactionMode
        return [.flashToast(title: layout.name, subtitle: subtitle, displayID: display(uuid: surface.displayUUID)?.id ?? activeDisplayID)]
    }

    private func resolvedRects(of surface: ZoneSurfaceKey) -> [CGRect] { display(uuid: surface.displayUUID).flatMap { display in resolvedZones(on: display, in: surface.spaceID) }?.rects ?? [] }

    private mutating func switchZoneLayout(hotkey: Int, on displayID: Display.ID?) -> [DesktopEffect] {
        switch (zones.layout(forQuickHotkey: hotkey), displayID.map(display(id:)) ?? activeDisplay) {
        case (let layout?, let display?): assignZoneLayout(layout, to: surfaceKey(for: display), announcing: String(localized: "Quick layout \(hotkey)", bundle: .module))
        case (nil, _), (_, nil): []
        }
    }

    // --- [TABS]

    mutating func selectTab(_ member: WindowSnapshot, in key: LogicalWorkspaceKey) -> [DesktopEffect] {
        switch (windows[member.id], projection(for: key)) {
        case (let live?, let shown?) where isWorkspaceVisible(key) && live.isVisible && live.isSameOccupant(as: member):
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

    private mutating func cycleZoneTab(on surface: ZoneSurfaceKey, zone: Int, order: SortOrder) -> [DesktopEffect] {
        let slot = ZoneSlotKey(surface: surface, zoneIndex: zone)
        let key = workspaceKey(on: surface)
        switch (zoneTabs[slot], projection(for: key)) {
        case (let group?, let shown?) where isWorkspaceVisible(key):
            let next = sequence(first: group.cycling(order)) { $0.cycling(order) }.prefix(group.windowIDs.count).first { candidate in
                candidate.activeWindowID.flatMap { id in shown.floatingFrames[id] } != nil
            }
            return next.map { selected in
                zoneTabs[slot] = selected
                return focus(selected.activeWindowID)
            } ?? []
        default: return []
        }
    }

    // --- [EDITOR]

    private mutating func beginZoneEditing(_ surface: ZoneSurfaceKey) -> [DesktopEffect] {
        display(uuid: surface.displayUUID).map { display in
            let teardown = exitInteractionMode()
            let assigned = zones.layout(for: surface)
            let draft = assigned ?? ZoneLayout(name: String(localized: "Custom Grid", bundle: .module), kind: .columns(count: 2), spacing: policy.padding.windowGap)
            interactionMode = .zoneEditing(ZoneEditState(id: UUID(), surface: surface, display: display, assigned: assigned, layout: draft))
            return teardown
        } ?? []
    }

    mutating func finishZoneEditing(_ opening: ZoneEditState, applying draft: ZoneEditorModel?) -> [DesktopEffect] {
        let isOpen = interactionMode[case: \.zoneEditing]?.id == opening.id
        let isUnchanged = display(uuid: opening.surface.displayUUID) == opening.display && zones.layout(for: opening.surface)?.isSameDesign(as: opening.assigned) ?? (opening.assigned == nil)
        interactionMode = isOpen ? .idle : interactionMode
        return (isOpen && isUnchanged ? draft : nil).map { draft in assignZoneLayout(draft.layout(registeredIn: zones), to: opening.surface) } ?? []
    }

    // --- [DISPLAY_CHANGES]

    mutating func updateDisplays(_ next: [Display], active: Display.ID?, spaces: [UUID: Tagged<Space, UInt64>], managed surfaces: OrderedSet<ZoneSurfaceKey> = []) -> [DesktopEffect] {
        let previous = exchange(&displays, with: next)
        let interrupted = previous == next ? cancelStripSwipe() : exitSteering()
        let (priorWindows, priorStash) = (windows, stash)
        let renumbered = Dictionary(
            previous.compactMap { prior in
                prior.configuration.registeredUUID.flatMap { id in next.first { display in display.configuration.registeredUUID == id } }.flatMap { display in
                    display.id == prior.id ? nil : (prior.id, display.id)
                }
            }
        ) { first, _ in first }
        windows = renumbered.isEmpty ? windows : windows.mapValues { window in window.with { window in window.displayID = renumbered[window.displayID] ?? window.displayID } }
        stash.indices.forEach { index in stash[index].displayID = renumbered[stash[index].displayID] ?? stash[index].displayID }
        managedSurfaces = surfaces
        activeDisplayID = active ?? next.first(where: \.isMain)?.id ?? next.first?.id
        activeSpaceByDisplay = spaces
        retireTemporarySurfaces(of: Set(previous.lazy.filter { $0.configuration.registeredUUID == nil }.map(\.uuid)).subtracting(next.map(\.uuid)))
        layoutWorkspaces = layoutWorkspaces.mapValues { workspace in workspace.stripMotion.map { motion in next.contains(motion.display) } == false ? workspace.settled : workspace }
        let unstashed = restoreDeferredStash()
        let anchors = previous.keyed(by: \.id)
        let fallback = previous != next && policy.repositionOnDisplayChange ? activeDisplay : nil
        let moved = fallback.map { fallback in
            projectedWindows { window in !isParked(window.id) }.sorted { lhs, rhs in lhs.id < rhs.id }.map { window -> FrameWriteRequest? in
                let stashed = stash[id: window.id]
                let anchor = stashed?.displayID ?? window.displayID
                let source = display(id: anchor) ?? fallback
                let target = stashed.flatMap { entry in displays.outermost(toward: entry.edge, from: source.id) } ?? source
                let prior = (priorStash[id: window.id]?.displayID ?? priorWindows[window.id]?.displayID).flatMap { id in anchors[id] }
                let relocated = prior.map { ($0.uuid, $0.bounds, $0.usableBounds) != (target.uuid, target.bounds, target.usableBounds) } ?? (anchor != target.id)
                return relocated ? stashed.map { entry in reanchor(entry, on: target) } ?? relocate(window, to: target, from: prior) : nil
            }
        }
        let activated = completeWorkspaceActivation()
        return interrupted + unstashed + written(moved ?? []) + activated.effects + reconcileVisibleWorkspaces(excluding: activated.surface)
    }

    private mutating func exitSteering() -> [DesktopEffect] {
        switch interactionMode {
        case .zoneEditing(let edit) where displays.contains(edit.display): []
        case .capturingWorkspace, .switcher: []
        default: exitInteractionMode()
        }
    }

    private mutating func retireTemporarySurfaces(of departed: Set<UUID>) {
        zones = departed.isEmpty ? zones : zones.excludingDisplays(departed)
        zoneTabs = zoneTabs.filter { slot, _ in !departed.contains(slot.surface.displayUUID) }
        activeWorkspaceSlots = activeWorkspaceSlots.filter { surface, _ in !departed.contains(surface.displayUUID) }
    }

    private mutating func relocate(_ window: WindowSnapshot, to display: Display, from prior: Display?) -> FrameWriteRequest? {
        let fitted: CGRect? =
            switch (rememberedZones(for: window, on: display), prior) {
            case (let zoned?, _): zoned.frame
            case (nil, let prior?) where (prior.bounds, prior.usableBounds) != (display.bounds, display.usableBounds):
                WindowPlacement(.proportional(from: prior.usableBounds), in: display.usableBounds, current: window.frame, minimumSize: policy.minimumWindowSize)?.frame
            case (nil, _) where prior?.uuid != display.uuid || !display.bounds.intersects(window.frame): window.frame.clamped(to: display.usableBounds, minSize: policy.minimumWindowSize)
            case (nil, _): nil
            }
        return move(window.id, to: fitted ?? window.frame, on: display)
    }

    private mutating func reanchor(_ stashed: StashedWindow<WindowSnapshot.ID>, on display: Display) -> FrameWriteRequest? {
        let restored = stashed.restoredFrame.clamped(to: display.usableBounds, minSize: policy.minimumWindowSize)
        stash[id: stashed.id]?.displayID = display.id
        stash[id: stashed.id]?.restoredFrame = restored
        return park(stashed.id, animates: false)
    }
}

extension ZoneLayout {
    fileprivate func isSameDesign(as other: Self?) -> Bool {
        other.map { other in
            (id, name, kind, sensitivityRadius, spacing) == (other.id, other.name, other.kind, other.sensitivityRadius, other.spacing) && overlappingAlgorithm == other.overlappingAlgorithm
        } == true
    }
}
