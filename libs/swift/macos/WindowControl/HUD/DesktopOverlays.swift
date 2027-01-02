internal import CasePaths
internal import Desktop
internal import Foundation
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct DesktopOverlays: Equatable, Sendable {
    @CasePathable @dynamicMemberLookup enum Panel: Equatable, Sendable {
        case radial(WindowMenu)
        case switcher(SwitcherState)
        case zoneEditor(ZoneEditState)
        case capture(DesktopCaptureEditorModel<WindowSnapshot.ID>)
    }

    var panel: Panel?
    var preview: ZonePreviewSnapshot?
    var border: WindowSnapshot?
    var navigation: [UUID: WorkspaceNavigation] = [:]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    var overlays: DesktopOverlays { interactionOverlays(retaining: workspaceOverlays) }

    private var workspaceOverlays: DesktopOverlays {
        let border = focusedWindowID.flatMap { id in windows[id] }.flatMap { window in
            !isHiddenByWorkspace(window.id) && !unresponsive.contains(window.pid) && isProjectedVisible(window) ? window : nil
        }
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
}
