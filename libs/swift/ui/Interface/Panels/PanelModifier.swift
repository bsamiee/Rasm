internal import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct PanelModifier<PanelContent: View>: ViewModifier {
    @Environment(WindowScope.self) private var scope: WindowScope?
    @State private var region: CGRect?

    @Binding var isPresented: Bool

    let profile: PanelProfile
    let placement: PanelPlacement?
    let panelContent: () -> PanelContent

    func body(content: Content) -> some View {
        content.background {
            PanelAnchor(isPresented: $isPresented, profile: profile, placement: placement, scope: scope, region: region, content: isPresented ? panelContent() : nil).allowsHitTesting(false)
                .accessibilityHidden(true)
        }.onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .global)
        } action: { shown in
            region = shown
        }
    }
}

private struct PanelAnchor<Content: View>: NSViewRepresentable {
    final class Anchor: NSView {
        var update: (@MainActor () -> Void)?
        var pointer = CGPoint.zero

        override func hitTest(_: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            update?()
        }
    }

    @Binding var isPresented: Bool

    let profile: PanelProfile
    let placement: PanelPlacement?
    let scope: WindowScope?
    let region: CGRect?
    let content: Content?

    func makeCoordinator() -> SurfacePanel<Content> { SurfacePanel(profile: profile) }

    func makeNSView(context _: Context) -> Anchor { Anchor() }

    func updateNSView(_ anchor: Anchor, context: Context) {
        let panel = context.coordinator
        panel.inheritedScope = scope
        panel.onPresentationChanged = { [presentation = $isPresented] isShown in
            switch (isShown, presentation.wrappedValue) {
            case (false, true): presentation.wrappedValue = false
            case (true, _), (false, false): break
            }
        }
        switch panel.profile {
        case profile: break
        default: panel.applyProfile(profile)
        }
        anchor.update = { [weak anchor, weak panel, placement, content, region] in
            switch (content, region.flatMap { _ in anchor }.flatMap { anchor in (unsafe anchor.window).map { _ in anchor } }) {
            case (let content?, let anchor?):
                anchor.pointer = panel?.isPresented == true ? anchor.pointer : NSEvent.mouseLocation
                let place: PanelPlacement =
                    switch placement {
                    case .cursor(nil, let offset)?: .cursor(at: anchor.pointer, offset: offset)
                    case let stated?: stated
                    case nil: .beside(anchor)
                    }
                panel?.show(at: place) { content }
            case (nil, _), (_, nil): panel?.dismiss()
            }
        }
        anchor.update?()
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: SurfacePanel<Content>) {
        (anchor.update, coordinator.onPresentationChanged) = (nil, nil)
        coordinator.dismiss(reason: .closed, animated: false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func panel(isPresented: Binding<Bool>, _ profile: PanelProfile = .popover, at placement: PanelPlacement? = nil, @ContentBuilder content: @escaping () -> some View) -> some View {
        modifier(PanelModifier(isPresented: isPresented, profile: profile, placement: placement, panelContent: content))
    }
}
