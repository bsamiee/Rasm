internal import AppKit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class ScreenAnchor {
    private(set) var settledFrame: CGRect?

    @ObservationIgnored private weak var view: NSView?
    @ObservationIgnored private var report: Task<Void, Never>?

    var window: NSWindow? { view.flatMap { view in unsafe view.window } }
    var frame: CGRect? { view.flatMap { view in (unsafe view.window).map { window in window.convertToScreen(view.convert(view.bounds, to: nil)) } } }

    func follow(_ view: NSView, in window: NSWindow?) {
        self.view = window == nil ? self.view.flatMap { $0 === view ? nil : $0 } : view
        report =
            report
            ?? Task { [weak self] in
                self?.report = nil
                self?.settledFrame = self?.frame
            }
    }
}

private struct TooltipCard<Content: View>: View {
    @Environment(\.theme) private var theme

    let insets: EdgeInsets?
    let content: @MainActor () -> Content

    var body: some View {
        let spacing = theme.spacing
        content().font(theme.typography.caption).padding(insets ?? EdgeInsets(top: spacing.xs, leading: spacing.sm, bottom: spacing.xs, trailing: spacing.sm))
    }
}

private struct TooltipModifier<Card: View>: ViewModifier {
    private static var interruptions: NSEvent.EventTypeMask { [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel] }

    @Environment(\.hoverSession) private var shared

    @State private var own = HoverSession()
    @State private var anchor = ScreenAnchor()
    @State private var place: CGRect?
    @State private var hovered = (label: false, card: false)
    @State private var hold: HoverSession.Hold?
    @State private var monitor: EventMonitor?

    let overlay: Overlay
    let edge: Edge
    let dwell: HoverDwell
    let isPresented: Binding<Bool>?
    let insets: EdgeInsets?
    let card: @MainActor () -> Card

    private var session: HoverSession { shared ?? own }

    private var placed: Overlay {
        Overlay(overlay) { overlay in
            switch (overlay.placement, place) {
            case (.panel(let profile, _, let size), let place?):
                overlay.placement = .panel(profile, at: .anchored(rect: place, edge: edge), size: size)
                overlay.handoff = .cut
            case (.panel, nil), (.window, _), (.inline, _): ()
            }
        }
    }

    func body(content: Content) -> some View {
        let followsPointer = isPresented == nil
        let stated = isPresented.map { $0.wrappedValue && anchor.settledFrame != nil }
        let label = content.windowAnchor(anchor.follow).onHoverIntent(dwell: { session.dwell(dwell) }, isEnabled: followsPointer, { isInside in hover(label: isInside) })
        return label.overlay(
            placed, item: $place, id: \.self, onEnd: { _ in (place == nil ? isPresented : nil)?.wrappedValue = false },
            content: { _ in
                TooltipCard(insets: insets, content: card).onHoverIntent(dwell: { HoverDwell(exitDelay: dwell.exitDelay) }, isEnabled: followsPointer, { isInside in hover(card: isInside) })
            }
        ).onChange(of: stated, initial: true) { _, stated in place = stated.map { $0 ? anchor.frame : nil } ?? place }.onChange(of: anchor.settledFrame) { _, frame in
            place = place.flatMap { place in followsPointer && frame != place ? nil : frame }
        }.onChange(of: place != nil) { _, isOpen in settle(isOpen: isOpen) }.onDisappear {
            place = nil
            settle(isOpen: false)
        }
    }

    private func hover(label: Bool? = nil, card: Bool? = nil) {
        hovered = (label ?? hovered.label, card ?? hovered.card)
        place = hovered.label || hovered.card ? place ?? anchor.frame : nil
    }

    private func settle(isOpen: Bool) {
        hovered = isOpen ? hovered : (false, false)
        hold = isOpen ? hold ?? session.hold() : nil
        monitor = isOpen && isPresented == nil ? monitor ?? EventMonitor.local(matching: Self.interruptions, watch) : nil
    }

    private func watch(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyDown: interrupt()
        case _ where event.window === anchor.window: interrupt()
        default: ()
        }
        return event
    }

    private func interrupt() {
        place = nil
        session.reset()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func tooltip<Card: View>(
        edge: Edge = .bottom, dwell: HoverDwell = .tooltip, overlay: Overlay = .tooltip, isPresented: Binding<Bool>? = nil, insets: EdgeInsets? = nil,
        @ContentBuilder content: @escaping @MainActor () -> Card
    ) -> some View { modifier(TooltipModifier(overlay: overlay, edge: edge, dwell: dwell, isPresented: isPresented, insets: insets, card: content)) }
}
