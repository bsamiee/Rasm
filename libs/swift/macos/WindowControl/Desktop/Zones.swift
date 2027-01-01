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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [SNAPPING]

    func accepts(_ selection: ZonePreview.Selection) -> Bool {
        let display = display(id: selection.display.id)
        return display == selection.display && !selection.display.isRetired && display.map(surfaceKey(for:)) == selection.surface && zones.layout(for: selection.surface) == selection.zones.layout
            && display?.usableBounds == selection.zones.bounds
    }

    func resolvedZones(on display: Display) -> ZoneLayout.Resolved? { zones.layout(for: surfaceKey(for: display))?.resolved(in: display.usableBounds) }

    func selectZones(on display: Display, by select: (ZoneLayout.Resolved, ZoneSurfaceKey) -> [Int]) -> (selection: ZonePreview.Selection, frame: CGRect)? {
        let surface = surfaceKey(for: display)
        return zones.layout(for: surface).flatMap { layout in
            let zones = layout.resolved(in: display.usableBounds)
            let indices = select(zones, surface)
            return zones.combinedZonesRect(indices).map { frame in (ZonePreview.Selection(display: display, surface: surface, zones: zones, indices: indices), frame) }
        }
    }

    mutating func snap(_ window: WindowSnapshot, into zoned: (selection: ZonePreview.Selection, frame: CGRect), history: FrameHistoryPolicy = .record) -> [DesktopEffect] {
        let display = zoned.selection.display
        let request = move(window.id, to: zoned.frame, on: display, history: history)
        switch request {
        case nil where window.frame == zoned.frame && window.displayID == display.id: join(window, in: zoned.selection)
        case .some: managed[window.id, default: ManagedWindow()].pendingZones = zoned.selection
        case nil: managed[window.id]?.pendingZones = nil
        }
        return written([request])
    }

    mutating func join(_ window: WindowSnapshot, in selection: ZonePreview.Selection) {
        moveZoneTab(window.id, to: selection.indices.first.map { ZoneSlotKey(surface: selection.surface, zoneIndex: $0) })
        zones = window.bundleID.isEmpty ? zones : zones.remembering(selection.indices, for: appZone(of: window, on: selection.surface))
    }

    mutating func moveZoneTab(_ id: WindowSnapshot.ID, to slot: ZoneSlotKey? = nil) {
        let previous = zoneTabs.filter { key, group in key != slot && group.members.contains(id) }
        previous.forEach { key, group in
            let remaining = group.members.subtracting([id])
            let selected = group.active == id ? remaining.dropFirst(group.members.firstIndex(of: id) ?? 0).first ?? remaining.last : group.active
            zoneTabs[key] = selected.map { TileStack(remaining, recent: [$0] + group.recent.elements) }
        }
        switch slot {
        case let slot?: zoneTabs[slot] = zoneTabs[slot]?.focusing(id) ?? TileStack([id])
        case nil: break
        }
    }

    private func appZone(of window: WindowSnapshot, on surface: ZoneSurfaceKey) -> AppZoneKey { AppZoneKey(bundleID: window.bundleID, surface: surface, role: window.role, subrole: window.subrole) }

    func rememberedZones(for window: WindowSnapshot, on display: Display) -> (selection: ZonePreview.Selection, frame: CGRect)? {
        selectZones(on: display) { layout, surface in rememberedIndices(for: window, on: surface, in: layout) }
    }

    func rememberedIndices(for window: WindowSnapshot, on surface: ZoneSurfaceKey, in layout: ZoneLayout.Resolved) -> [Int] {
        let keys = window.bundleID.isEmpty ? [] : [appZone(of: window, on: surface), AppZoneKey(bundleID: window.bundleID, surface: surface)]
        return keys.firstNonNil { key -> [Int]? in
            let valid = zones.appMemory[key, default: []].filter { index in layout.rect(at: index) != nil }
            return valid.isEmpty ? nil : valid
        } ?? []
    }

    mutating func placeNewWindow(_ window: WindowSnapshot) -> [DesktopEffect] {
        let relocation = policy.openWindowOnActiveMonitor ? activeDisplay.flatMap { $0.id == window.displayID ? nil : $0 } : nil
        return (relocation ?? display(for: window)).map { display in
            switch rememberedZones(for: window, on: display) {
            case let zoned?: snap(window, into: zoned)
            case nil where relocation != nil:
                WindowPlacement(PlacementPreset.anchor(anchor: .center).action, in: display.usableBounds, current: window.frame, minimumSize: policy.minimumWindowSize).map { placement in
                    place(window.id, at: placement, on: display)
                } ?? []
            case nil: []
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
        let display = display(uuid: surface.displayUUID)
        let resolved = display.map { display in layout.resolved(in: display.usableBounds) }
        zoneTabs = zoneTabs.filter { slot, _ in slot.surface != surface || resolved?.rect(at: slot.zoneIndex) != nil }
        interactionMode = interactionMode[case: \.zoneEditing]?.surface == surface ? .idle : interactionMode
        return [.flashToast(title: layout.name, subtitle: subtitle, displayID: display?.id ?? activeDisplayID)]
    }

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
            switch (shown.backgroundTabs[member.id], zoneTabs.first { slot, group in slot.surface == key.surface && group.members.contains(member.id) }) {
            case (.some, _): return cancelStripSwipe() + selectLayoutMember(member.id, in: key, over: shown)
            case (nil, let (slot, group)?) where shown.floatingFrames[member.id] != nil:
                zoneTabs[slot] = group.focusing(member.id)
                return cancelStripSwipe() + focus(member.id)
            default: return []
            }
        default: return []
        }
    }

    private mutating func cycleZoneTab(on surface: ZoneSurfaceKey, zone: Int, order: SortOrder) -> [DesktopEffect] {
        let slot = ZoneSlotKey(surface: surface, zoneIndex: zone)
        let key = workspaceKey(on: surface)
        switch zoneTabs[slot] {
        case let group? where isWorkspaceVisible(key):
            let shown = projection(for: key)
            let members = group.members.indices.lazy.compactMap { index in group.member(offsetBy: order == .forward ? index + 1 : -index - 1) }
            return members.first { shown?.floatingFrames[$0] != nil }.map { selected in
                zoneTabs[slot] = group.focusing(selected)
                return focus(selected)
            } ?? []
        default: return []
        }
    }

    // --- [EDITOR]

    private mutating func beginZoneEditing(_ surface: ZoneSurfaceKey) -> [DesktopEffect] {
        display(uuid: surface.displayUUID).map { display in
            let teardown = exitInteractionMode()
            let assigned = zones.layout(for: surface)
            let draft = assigned ?? ZoneLayout(name: String(localized: "Custom Grid", bundle: .module), kind: policy.initialZoneKind ?? .columns(count: 2), spacing: policy.padding.windowGap)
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
        let interrupted = displays == next && activeSpaceByDisplay == spaces ? [] : exitSteering(on: next)
        let previous = exchange(&displays, with: next)
        let (priorWindows, priorStash) = (windows, stash)
        let registered = Dictionary(next.compactMap { display in display.configuration.registeredUUID.map { ($0, display.id) } }) { first, _ in first }
        let renumbered = Dictionary(previous.compactMap { prior in prior.configuration.registeredUUID.flatMap { registered[$0] }.flatMap { $0 == prior.id ? nil : (prior.id, $0) } }) { first, _ in
            first
        }
        windows = renumbered.isEmpty ? windows : windows.mapValues { window in window.with { window in window.displayID = renumbered[window.displayID] ?? window.displayID } }
        stash.indices.forEach { index in stash[index].displayID = renumbered[stash[index].displayID] ?? stash[index].displayID }
        managedSurfaces = surfaces
        activeDisplayID = (active.flatMap(display(id:)) ?? defaultDisplay)?.id
        activeSpaceByDisplay = spaces
        retireTemporarySurfaces(of: Set(previous.lazy.filter { $0.configuration.registeredUUID == nil }.map(\.uuid)).subtracting(next.map(\.uuid)))
        settleHiddenMotions()
        let unstashed = restoreDeferredStash()
        let anchors = previous.keyed(by: \.id)
        let fallback = previous != next && policy.repositionOnDisplayChange ? activeDisplay : nil
        let moved = fallback.map { fallback in
            projectedWindows { window in !isParked(window.id) }.sorted { lhs, rhs in lhs.id < rhs.id }.map { window -> FrameWriteRequest? in
                let stashed = stash[id: window.id]
                let anchor = stashed?.displayID ?? window.displayID
                let source = display(id: anchor) ?? fallback
                let target = stashed.flatMap { entry in displays.outermost(toward: entry.edge, from: source.id, minimumOverlap: policy.minimumStashOverlap) } ?? source
                let prior = (priorStash[id: window.id]?.displayID ?? priorWindows[window.id]?.displayID).flatMap { id in anchors[id] }
                let relocated = prior.map { ($0.uuid, $0.bounds, $0.usableBounds) != (target.uuid, target.bounds, target.usableBounds) } ?? (anchor != target.id)
                return relocated ? stashed.map { entry in reanchor(entry, on: target) } ?? relocate(window, to: target, from: prior) : nil
            }
        }
        let activated = completeWorkspaceActivation()
        return interrupted + unstashed + written(moved ?? []) + activated.effects + reconcileVisibleWorkspaces(excluding: activated.surface)
    }

    private mutating func exitSteering(on next: [Display]) -> [DesktopEffect] {
        switch interactionMode {
        case .zoneEditing(let edit) where next.contains(edit.display): []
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
