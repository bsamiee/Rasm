internal import Algorithms
internal import CasePaths
internal import CasePathsCore
public import CoreGraphics
public import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import Keyboard
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct DesktopOverlays: Equatable, Sendable {
    @CasePathable @dynamicMemberLookup enum Panel: Equatable, Sendable {
        case radial(RadialState, selection: WindowCommand?, canAdvance: Bool)
        case switcher(SwitcherState)
        case zoneEditor(ZoneEditState)
        case capture(DesktopCaptureEditorModel<WindowSnapshot.ID>)
    }

    var panel: Panel?
    var preview: ZonePreviewSnapshot?
    var border: WindowSnapshot?
    var navigation: [UUID: WorkspaceNavigation] = [:]
}

public struct ZonePreviewSnapshot: Equatable, Sendable {
    public let displayID: Display.ID
    public let canvasBounds: CGRect
    public let zoneRects: [CGRect]
    public let activeIndices: Set<Int>
    public var spannedIndices: Set<Int> = []
    var guide: DragDropTarget?
    var windowFrame: CGRect?
    var windowCornerRadii: BezelRadii?
    var displays: [Display] = []
    var isSnapping = false
    var cursor: CGPoint?

    var target: CGRect {
        let union = (spannedIndices.isEmpty ? activeIndices : spannedIndices).lazy.filter(zoneRects.indices.contains).reduce(CGRect.null) { union, index in union.union(zoneRects[index]) }
        return union.isNull ? canvasBounds : union
    }

    func surfaces(from entrance: CGRect, padding: CGFloat) -> [(Display.ID, CGRect)] {
        let coverage = zoneRects.reduce(entrance) { bounds, zone in bounds.union(zone) }.union(target).union(guide?.bounds ?? .null)
        let footprint = coverage.insetBy(dx: -padding, dy: -padding)
        return displays.isEmpty
            ? [(displayID, footprint)]
            : displays.compactMap { display in
                let bounds = footprint.intersection(display.bounds)
                return bounds.isFiniteNonEmpty ? (display.id, bounds) : nil
            }
    }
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
        switch desktop.projection(for: key) {
        case let shown? where desktop.isWorkspaceVisible(key):
            workspace = key
            workspaces = desktop.workspaceKeys.filter { $0.surface == key.surface }.sorted { lhs, rhs in lhs.slot < rhs.slot }
            display = shown.display
            let settings = desktop.settings.overlays.navigation
            peeks =
                settings.peekSize > 0 && settings.marginRatio < 0.5
                ? shown.strip?.edgePeeks(parked: shown.offscreen) { id in desktop.windows[id].map { window in window.title.isEmpty ? window.appName : window.title } } ?? [] : []
            let order = shown.strip?.columns.flatMap(\.members) ?? shown.tree?.windowIDs ?? []
            let tiled = Dictionary(grouping: order) { shown.backgroundTabs[$0] ?? $0 }.lazy.compactMap { owner, ids -> Tabs? in
                let members = IdentifiedArray(ids.compactMap { id in desktop.windows[id] }) { first, _ in first }
                return switch (members.first, desktop.windows[owner], shown.frames[owner]) {
                case (let first?, let active?, let region?) where members.count > 1: Tabs(id: .layout(first.id), active: active, members: members, region: region)
                default: nil
                }
            }
            let zoned = desktop.zoneTabs.lazy.filter { slot, _ in slot.surface == key.surface }.compactMap { slot, group -> Tabs? in
                let members = IdentifiedArray(group.windowIDs.compactMap { id in shown.floatingFrames[id].flatMap { _ in desktop.windows[id] } }) { first, _ in first }
                let active = group.activeWindowID.flatMap { id in members[id: id] } ?? members.first
                return switch (active, active.flatMap { shown.floatingFrames[$0.id] }) {
                case (let active?, let region?) where members.count > 1: Tabs(id: .zone(slot), active: active, members: members, region: region)
                default: nil
                }
            }
            tabs =
                settings.tabHeight == 0
                ? []
                : chain(tiled, zoned).sorted { lhs, rhs in
                    switch (lhs.id, rhs.id) {
                    case (.layout(let left), .layout(let right)): left < right
                    case (.zone(let left), .zone(let right)): left.zoneIndex < right.zoneIndex
                    case (.layout, .zone): true
                    case (.zone, .layout): false
                    }
                }
            switch (peeks.isEmpty, tabs.isEmpty, workspaces.count) {
            case (true, true, ...1): return nil
            default: ()
            }
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StripWorkspace {
    func edgePeeks(parked: Set<WindowID> = [], title: (WindowID) -> String? = { _ in nil }) -> [StripEdgePeek] {
        zip(columns.indexed(), tracks).compactMap { column, track -> StripEdgePeek? in
            let start = track.start - viewport.offset
            let edge: Direction? =
                switch start {
                case ...(-track.length): axis.lanes.edges.near
                case viewportLength...: axis.lanes.edges.far
                case _ where column.element.members.allSatisfy(parked.contains): start + track.length / 2 < viewportLength / 2 ? axis.lanes.edges.near : axis.lanes.edges.far
                default: nil
                }
            return edge.map { side in StripEdgePeek(column: column.element.id, index: column.index, edge: side, titles: column.element.members.compactMap(title)) }
        }
    }
}

extension DesktopState {
    func command(boundTo event: DesktopEvent) -> WindowCommand? {
        let link: BindingLink<SystemShortcut>? =
            switch event {
            case .input(.hotKey(_, let shortcut, .pressed)): bindings.link(for: shortcut)
            case .input(.keyChord(let shortcut)): bindings.link(matching: shortcut)
            default: nil
            }
        return link.map { link in
            switch link.command {
            case .cycle(let id, _, _): focusedWindowID.flatMap { window in managed[window, default: ManagedWindow()].cycle.cursors[id]?.step } ?? link.command
            default: link.command
            }
        }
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

    var overlays: DesktopOverlays { interactionOverlays(retaining: workspaceOverlays) }

    private var workspaceOverlays: DesktopOverlays {
        let border = focusedWindowID.flatMap { id in windows[id] }.flatMap { window in
            managed[window.id]?.isParked != true && !unresponsive.contains(window.pid) && isProjectedVisible(window) ? window : nil
        }
        let navigation = displays.lazy.compactMap { display in WorkspaceNavigation(workspaceKey(on: surfaceKey(for: display)), in: self).map { shown in (display.uuid, shown) } }
        return DesktopOverlays(border: border, navigation: Dictionary(navigation) { first, _ in first })
    }
}
