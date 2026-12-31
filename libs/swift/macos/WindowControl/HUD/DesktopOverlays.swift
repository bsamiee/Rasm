internal import Algorithms
internal import CasePaths
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import Keyboard
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct DesktopOverlays: Equatable, Sendable {
    @CasePathable @dynamicMemberLookup enum Panel: Equatable, Sendable {
        case radial(RadialMenuPresentation)
        case switcher(SwitcherState)
        case zoneEditor(ZoneEditState)
        case capture(DesktopCaptureEditorModel<WindowSnapshot.ID>)
    }

    var panel: Panel?
    var preview: ZonePreviewSnapshot?
    var border: WindowSnapshot?
    var navigation: [UUID: WorkspaceNavigation] = [:]
}

struct StripEdgePeek: Hashable, Sendable {
    let column: UUID
    let index: Int
    let edge: Direction
    let titles: [String]
}

struct WorkspaceNavigation: Equatable, Sendable {
    struct Tabs: Equatable, Identifiable, Sendable {
        enum ID: Hashable, Sendable {
            case layout(WindowSnapshot.ID)
            case zone(ZoneSlotKey)
        }

        let id: ID
        let active: WindowSnapshot
        let members: IdentifiedArrayOf<WindowSnapshot>
        let region: CGRect
    }

    let workspace: LogicalWorkspaceKey
    let workspaces: [LogicalWorkspaceKey]
    let display: Display
    let peeks: [StripEdgePeek]
    let tabs: [Tabs]

    init?(_ key: LogicalWorkspaceKey, in desktop: DesktopState) {
        switch desktop.isWorkspaceVisible(key) ? desktop.projection(for: key) : nil {
        case let shown?:
            workspace = key
            workspaces = desktop.workspaceKeys.filter { $0.surface == key.surface }.sorted { lhs, rhs in lhs.slot < rhs.slot }
            display = shown.display
            let settings = desktop.settings.overlays.navigation
            peeks =
                settings.peekSize > 0 && settings.marginRatio < 0.5 ? shown.strip?.edgePeeks(using: shown.stripGeometry, parked: shown.offscreen) { id in desktop.windows[id]?.displayTitle } ?? [] : []
            tabs = settings.tabHeight == 0 ? [] : shown.tabs(on: key.surface, in: desktop)
            switch workspaces.count {
            case ...1 where peeks.isEmpty && tabs.isEmpty: return nil
            default: ()
            }
        case nil: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceProjection {
    fileprivate func tabs(on surface: ZoneSurfaceKey, in desktop: DesktopState) -> [WorkspaceNavigation.Tabs] {
        let order = strip?.columns.flatMap(\.members) ?? tree?.windowIDs ?? []
        let tiled = Dictionary(grouping: order) { backgroundTabs[$0] ?? $0 }.compactMap { owner, ids -> WorkspaceNavigation.Tabs? in
            let members = IdentifiedArray(ids.compactMap { id in desktop.windows[id] }) { first, _ in first }
            return switch (members.first, members[id: owner], frames[owner]) {
            case (let first?, let active?, let region?) where members.count > 1: .init(id: .layout(first.id), active: active, members: members, region: region)
            default: nil
            }
        }
        let zoned = desktop.zoneTabs.lazy.filter { slot, _ in slot.surface == surface }.compactMap { slot, group -> WorkspaceNavigation.Tabs? in
            let members = IdentifiedArray(group.windowIDs.compactMap { id in floatingFrames[id] == nil ? nil : desktop.windows[id] }) { first, _ in first }
            let active = group.activeWindowID.flatMap { id in members[id: id] } ?? members.first
            return switch (active, active.flatMap { floatingFrames[$0.id] }) {
            case (let active?, let region?) where members.count > 1: .init(id: .zone(slot), active: active, members: members, region: region)
            default: nil
            }
        }
        return chain(tiled, zoned).sorted { lhs, rhs in
            switch (lhs.id, rhs.id) {
            case (.layout(let left), .layout(let right)): left < right
            case (.zone(let left), .zone(let right)): left.zoneIndex < right.zoneIndex
            case (.layout, .zone): true
            case (.zone, .layout): false
            }
        }
    }
}

extension StripWorkspace {
    func edgePeeks(using geometry: Geometry? = nil, parked: Set<WindowID> = [], title: (WindowID) -> String? = { _ in nil }) -> [StripEdgePeek] {
        zip(columns.indexed(), geometry?.tracks ?? tracks).compactMap { column, track -> StripEdgePeek? in
            let start = track.start - viewport.offset
            let edge: Direction? =
                switch start {
                case ...(-track.length): axis.edges.near
                case viewportLength...: axis.edges.far
                case _ where column.element.members.allSatisfy(parked.contains): start + track.length / 2 < viewportLength / 2 ? axis.edges.near : axis.edges.far
                default: nil
                }
            return edge.map { side in StripEdgePeek(column: column.element.id, index: column.index, edge: side, titles: column.element.members.compactMap(title)) }
        }
    }
}

extension DesktopState {
    var overlays: DesktopOverlays { interactionOverlays(retaining: workspaceOverlays) }

    private var workspaceOverlays: DesktopOverlays {
        let border = focusedWindowID.flatMap { id in windows[id] }.flatMap { window in !isParked(window.id) && !unresponsive.contains(window.pid) && isProjectedVisible(window) ? window : nil }
        let navigation = displays.lazy.compactMap { display in WorkspaceNavigation(workspaceKey(on: surfaceKey(for: display)), in: self).map { shown in (display.uuid, shown) } }
        return DesktopOverlays(border: border, navigation: Dictionary(navigation) { first, _ in first })
    }

    func interactionOverlays(retaining shown: @autoclosure () -> DesktopOverlays) -> DesktopOverlays {
        let visible = isMissionControlActive ? nil : shown()
        return visible.map { base in
            let interaction: (panel: DesktopOverlays.Panel?, preview: ZonePreviewSnapshot?) =
                switch interactionMode {
                case .idle, .swiping: (nil, nil)
                case .radial(let radial): radialOverlay(radial)
                case .dragging(let drag): (nil, drag.preview(in: self))
                case .switcher(let state): (.switcher(state), nil)
                case .zoneEditing(let edit): (.zoneEditor(edit), nil)
                case .capturingWorkspace(let draft): (.capture(draft), nil)
                }
            return DesktopOverlays(panel: interaction.panel, preview: interaction.preview, border: base.border, navigation: base.navigation)
        } ?? DesktopOverlays()
    }

    func command(boundTo event: DesktopEvent) -> WindowCommand? {
        event[case: \.input]?.keyPress(in: bindings, windows: windows).flatMap { link, target in
            let progress = target.flatMap { window in managed[window.id]?.cycle } ?? .init()
            return CommandSelection(link.command, shiftHeld: link.trigger.modifiers.contains(.shift), cycling: .resumeCurrent, origin: link.sequenceOriginID, from: progress)?.command
        }
    }
}
