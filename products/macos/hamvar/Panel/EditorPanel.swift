private import Foundation
private import IdentifiedCollections
private import InputMapping
private import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct EditorPanel: View {
    let editor: Navigation.Editor
    let session: Session
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        switch editor {
        case .setup: panel("Set up \(ProcessInfo.processInfo.processName)", width: ControlPanel.width) { ScrollView { SetupView() }.scrollBounceBehavior(.basedOnSize).fittedScrollHeight() }
        case .events: panel("Event Viewer") { EventViewer() }
        case .ring: panel("Radial Menu", width: 640) { RingEditor() }
        case .macro(let id): panel(session.store.preferences.macros.macros[id: id].map { "\($0.name)" } ?? "Macro") { MacroEditor(id: id) }
        case .binding(let id, let phase): panel(session.store.preferences.bindings[row: id].map { "\($0.title)" } ?? "Binding") { BindingEditor(id: id, phase: phase) }
        }
    }

    private func panel(_ title: LocalizedStringResource, width: CGFloat = 720, @ContentBuilder content: () -> some View) -> some View {
        let height = editor == .setup ? nil : width
        return VStack(spacing: spacing.section) {
            HStack {
                Text(title).fontWeight(.semibold).lineLimit(1).accessibilityHeading(.h1)
                Spacer()
                if editor != .setup { Button("Close", systemImage: "xmark.circle.fill", action: session.navigation.dismiss).labelStyle(.iconOnly).keyboardShortcut("w") }
            }.contentShape(.rect).gesture(WindowDragGesture())
            session.issueRow
            content().id(editor).frame(idealHeight: height, maxHeight: height)
        }.sessionPanel(session, width: width, padding: spacing.contentPadding)
    }
}
