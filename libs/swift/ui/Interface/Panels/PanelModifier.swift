internal import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private protocol PresentedPanel: AnyObject {
    var profile: PanelProfile { get }
    var isPresented: Bool { get }
    var inheritedScope: WindowScope? { get set }
    var onPresentationChanged: (@MainActor (Bool) -> Void)? { get set }

    func applyProfile(_ updated: PanelProfile)
    func dismiss(reason: DismissReason, animated: Bool)
}

@MainActor private final class PanelPresenter {
    struct Request {
        let presentation: Binding<Bool>
        let profile: PanelProfile
        let placement: PanelPlacement?
        let scope: WindowScope?
        let make: @MainActor () -> any PresentedPanel
        let show: @MainActor (any PresentedPanel, PanelPlacement) -> Bool
    }

    private struct Turn: Equatable {
        let request: Reference<Request>
        let window: ObjectIdentifier?
    }

    private var panel: (any PresentedPanel)?
    private var answered: Turn?
    private var cursor = CGPoint.zero
    private var refusal: Task<Void, any Error>? { didSet { oldValue?.cancel() } }

    isolated deinit {
        refusal?.cancel()
        panel?.dismiss(reason: .closed, animated: false)
    }

    func reconcile(_ request: Reference<Request>, beside view: NSView, in window: NSWindow?) {
        let turn = Turn(request: request, window: window.map(ObjectIdentifier.init))
        switch turn {
        case answered: ()
        default:
            (answered, refusal) = (turn, nil)
            answer(request.value, beside: view, isMounted: window != nil)
        }
    }

    func close() {
        answered = nil
        panel?.onPresentationChanged = nil
        panel?.dismiss(reason: .closed, animated: false)
    }

    private func answer(_ request: Request, beside view: NSView, isMounted: Bool) {
        switch (request.presentation.wrappedValue, isMounted) {
        case (_, false): close()
        case (false, true): panel?.dismiss(reason: .programmatic, animated: true)
        case (true, true): show(request, on: panel ?? request.make(), beside: view)
        }
    }

    private func show(_ request: Request, on panel: any PresentedPanel, beside view: NSView) {
        self.panel = panel
        cursor = panel.isPresented ? cursor : NSEvent.mouseLocation
        panel.inheritedScope = request.scope
        panel.onPresentationChanged = { [presentation = request.presentation] isShown in presentation.commit(isShown && presentation.wrappedValue) }
        switch panel.profile {
        case request.profile: ()
        default: panel.applyProfile(request.profile)
        }
        let placement: PanelPlacement =
            switch request.placement {
            case .cursor(nil, let offset)?: .cursor(at: cursor, offset: offset)
            case let stated?: stated
            case nil: .beside(view)
            }
        refusal = request.show(panel, placement) ? nil : refusing(request.presentation)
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
    @State private var presenter = PanelPresenter()

    let isPresented: Binding<Bool>
    let profile: PanelProfile
    let placement: PanelPlacement?
    let panelContent: () -> PanelContent

    private var request: PanelPresenter.Request {
        PanelPresenter.Request(
            presentation: isPresented, profile: profile, placement: placement, scope: scope, make: { [profile] in SurfacePanel<PanelContent>(profile: profile) },
            show: { [panelContent] panel, placement in (panel as? SurfacePanel<PanelContent>)?.show(at: placement, content: panelContent) == true })
    }

    func body(content: Content) -> some View {
        let request = Reference(request)
        content.windowAnchor { [presenter, region] view, window in presenter.reconcile(request, beside: view, in: region.flatMap { _ in window }) }.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { shown in
            region = shown
        }.onDisappear { presenter.close() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePanel: PresentedPanel {}

extension View {
    public func panel(isPresented: Binding<Bool>, _ profile: PanelProfile = .popover, at placement: PanelPlacement? = nil, @ContentBuilder content: @escaping () -> some View) -> some View {
        modifier(PanelModifier(isPresented: isPresented, profile: profile, placement: placement, panelContent: content))
    }
}
