public import Desktop
internal import Foundation
public import Tagged

// --- [MODELS] --------------------------------------------------------------------------

public struct DesktopSnapshot: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case idle
        case radial
        case dragging
        case switcher
        case zoneEditing
        case capturingWorkspace
        case swiping
    }

    public let displays: [DisplayFrame]
    public let activeDisplayID: DisplayFrame.ID?
    public let activeSpaceID: Tagged<Space, UInt64>?
    public let windows: [WindowSnapshot]
    public let focusedWindowID: WindowSnapshot.ID?
    public let zones: ZoneStore
    public let stashed: [StashEntry<WindowSnapshot.ID>]
    public let workspaces: [WorkspaceSnapshot]
    public let workspaceLayouts: [WorkspaceLayoutSnapshot]
    public let activeWorkspace: LogicalWorkspaceKey?
    public let placement: WorkspacePlacementProgress?
    public let projectedWindowIDs: Set<WindowSnapshot.ID>
    public let mode: Mode
}

extension DesktopSnapshot {
    public init() { self.init(DesktopState()) }

    init(_ state: DesktopState) {
        let mode: Mode =
            switch state.interactionMode {
            case .idle: .idle
            case .radial: .radial
            case .dragging: .dragging
            case .switcher: .switcher
            case .zoneEditing: .zoneEditing
            case .capturingWorkspace: .capturingWorkspace
            case .swiping: .swiping
            }
        let windows = state.orderedWindows
        let members = Dictionary(grouping: windows, by: { window in state.workspaceKey(for: window) })
        let workspaces = state.workspaceKeys.sorted { lhs, rhs in
            (lhs.surface.displayUUID.uuidString, lhs.surface.spaceID, lhs.slot) < (rhs.surface.displayUUID.uuidString, rhs.surface.spaceID, rhs.slot)
        }.map { key in WorkspaceSnapshot(id: key, mode: state.layoutMode(for: key), windowIDs: members[key, default: []].map(\.id), isVisible: state.isWorkspaceVisible(key)) }
        self.init(
            displays: state.displays, activeDisplayID: state.activeDisplayID, activeSpaceID: state.activeSpaceID, windows: windows, focusedWindowID: state.focusedWindowID, zones: state.zones,
            stashed: state.stash.entries.values.sorted { lhs, rhs in lhs.windowID < rhs.windowID }, workspaces: workspaces,
            workspaceLayouts: state.workspaceLayouts.values.sorted { lhs, rhs in (lhs.name, lhs.id) < (rhs.name, rhs.id) }, activeWorkspace: state.activeWorkspace,
            placement: state.pendingWorkspacePlacement?.progress, projectedWindowIDs: state.projectedWindowIDs(in: members), mode: mode)
    }
}
