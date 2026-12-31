internal import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private final class PanelPresenter<Content: View> {
    private var panel: SurfacePanel<Content>?
    private weak var anchor: NSView?
    private weak var window: NSWindow?
    private var placement: PanelPlacement?
    private var region: CGRect?
    private var cursor: CGPoint?
    private var refusal: Task<Void, any Error>? { didSet { oldValue?.cancel() } }

    isolated deinit {
        refusal?.cancel()
        panel?.dismiss(reason: .closed, animated: false)
    }

    func reconcile(
        _ view: NSView, in window: NSWindow?, region: CGRect?, presentation: Binding<Bool>, profile: PanelProfile, placement: PanelPlacement?, scope: WindowScope?, content: (() -> Content)?
    ) {
        switch (window, region, presentation.wrappedValue ? content : nil) {
        case (nil, _, _) where anchor === view: close()
        case (nil, _, _), (_, nil, _): ()
        case (_, _, nil):
            (cursor, refusal) = (nil, nil)
            panel?.onPresentationChanged = nil
            panel?.isPresented = false
        case (let window?, let region?, let content?):
            let moved = anchor !== view || self.window !== window || self.region != region || self.placement != placement || panel?.inheritedScope !== scope
            (anchor, self.window, self.region, self.placement) = (view, window, region, placement)
            let current = panel ?? SurfacePanel<Content>(profile: profile)
            panel = current
            current.inheritedScope = scope
            current.applyProfile(profile)
            let target = resolve(placement ?? .beside(view))
            current.onPresentationChanged = { [weak self, weak current] isShown in
                switch self?.panel {
                case let panel? where panel === current && !isShown:
                    self?.cursor = nil
                    presentation.commit(false)
                case .some, nil: ()
                }
            }
            let accepted = current.updateContent(content, at: target, moved: moved)
            refusal = accepted || current.isPresented ? nil : refusing(presentation)
        }
    }

    func close() {
        (anchor, window, cursor, refusal, placement, region) = (nil, nil, nil, nil, nil, nil)
        panel?.onPresentationChanged = nil
        panel.take()?.dismiss(reason: .closed, animated: false)
    }

    private func resolve(_ placement: PanelPlacement) -> PanelPlacement {
        switch placement {
        case .cursor(nil, let offset):
            cursor = cursor ?? NSEvent.mouseLocation
            return .cursor(at: cursor, offset: offset)
        default: return placement
        }
    }

    private func refusing(_ presentation: Binding<Bool>) -> Task<Void, any Error> {
        Task { @MainActor in
            try Task.checkCancellation()
            presentation.commit(false)
        }
    }
}

private struct PanelModifier<PanelContent: View>: ViewModifier {
    @Environment(WindowScope.self) private var scope: WindowScope?

    @State private var region: CGRect?
    @State private var presenter = PanelPresenter<PanelContent>()

    let isPresented: Binding<Bool>
    let profile: PanelProfile
    let placement: PanelPlacement?
    let panelContent: () -> PanelContent

    func body(content: Content) -> some View {
        let build = isPresented.wrappedValue ? panelContent : nil
        content.windowAnchor(followsLayout: false) { [presenter, region, scope, profile, placement, isPresented] view, window in
            presenter.reconcile(view, in: window, region: region, presentation: isPresented, profile: profile, placement: placement, scope: scope, content: build)
        }.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { shown in
            region = shown
        }.onDisappear { presenter.close() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func panel(isPresented: Binding<Bool>, _ profile: PanelProfile = .popover, at placement: PanelPlacement? = nil, @ContentBuilder content: @escaping () -> some View) -> some View {
        modifier(PanelModifier(isPresented: isPresented, profile: profile, placement: placement, panelContent: content))
    }
}
