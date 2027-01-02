private import Encoding
private import Files
internal import Foundation
private import Hosting
private import IdentifiedCollections
private import InputMapping
private import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct EditorPanel: View {
    let editor: Navigation.Editor
    let session: Session
    @Environment(\.theme.spacing) private var spacing
    @Environment(\.theme.panels) private var panels

    var body: some View {
        let size = panels.editorSize
        switch editor {
        case .setup: panel(Text("Set up \(AppIdentity.displayName)"), width: panels.menuWidth) { SetupView() }
        case .mapping(let url): panel(Text("Review configuration"), width: size.width, height: size.height) { ScrollView { MappingImport(source: url, onClose: dismiss) } }
        case .events: panel(Text("Event Viewer"), width: size.width, height: size.height) { EventViewer() }
        case .radialMenu: panel(Text("Radial Menu"), width: min(size.width, size.height), height: size.height) { RadialMenuSettingsView() }
        case .macro(let id):
            let name = session.store.macros.entries[id: id]?.known.name
            panel(name.map { Text(verbatim: $0) } ?? Text("Macro"), width: size.width, height: size.height) { MacroEditor(id: id) }
        case .binding(let id, let phase):
            let title = session.store.snapshot[binding: id]?.title
            panel(title.map { Text(verbatim: $0) } ?? Text("Binding"), width: size.width, height: size.height) { BindingEditor(id: id, phase: phase) }
        }
    }

    private func dismiss() { session.navigation.editors.step(.back) }

    private func panel(_ title: Text, width: CGFloat, height: CGFloat? = nil, @ContentBuilder content: () -> some View) -> some View {
        VStack(spacing: spacing.section) {
            PanelHeader(dismiss: editor == .setup ? nil : dismiss, draggable: true) { title }
            session.issueRow
            content().id(editor).frame(idealHeight: height, maxHeight: height)
        }.sessionPanel(session, width: width, padding: spacing.contentPadding)
    }
}
