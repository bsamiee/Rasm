public import AppKit
internal import CasePathsCore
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
    let role: Typography.Role
    let content: @MainActor () -> Content

    var body: some View {
        let spacing = theme.spacing
        content().textRole(role).padding(insets ?? EdgeInsets(top: spacing.xs, leading: spacing.sm, bottom: spacing.xs, trailing: spacing.sm))
    }
}

private struct TooltipModifier<Card: View>: ViewModifier {
    @Environment(\.hoverSession) private var shared

    @State private var own = HoverSession()
    @State private var anchor = ScreenAnchor()
    @State private var place: CGRect?
    @State private var hovered = (label: false, card: false)
    @State private var hold: HoverSession.Hold?
    @State private var monitor: EventMonitor?

    let overlay: Overlay
    let placement: (@MainActor (CGRect) -> PanelPlacement)?
    let dwell: HoverDwell
    let isPresented: Binding<Bool>?
    let interruptions: NSEvent.EventTypeMask
    let insets: EdgeInsets?
    let role: Typography.Role
    let card: @MainActor () -> Card

    private var session: HoverSession { shared ?? own }

    private var placed: Overlay {
        let position = place.flatMap { frame in placement.map { $0(frame) } }
        return overlay.placement.panel.flatMap { profile, _, size in position.map { point in Overlay(overlay) { $0.placement = .panel(profile, at: point, size: size) } } } ?? overlay
    }

    func body(content: Content) -> some View {
        let followsPointer = isPresented == nil
        let stated = isPresented.map { $0.wrappedValue && anchor.settledFrame != nil }
        let events = followsPointer && place != nil ? interruptions : []
        let label = content.windowAnchor(anchor.follow).onHoverIntent(dwell: { session.dwell(dwell) }, isEnabled: followsPointer, { isInside in hover(label: isInside) })
        return label.overlay(
            placed, item: $place, id: \.self,
            onEnd: { _ in
                switch place {
                case .some: return
                case nil: isPresented?.wrappedValue = false
                }
            },
            content: { _ in
                TooltipCard(insets: insets, role: role, content: card).onHoverIntent(
                    dwell: { HoverDwell(exitDelay: dwell.exitDelay) }, isEnabled: followsPointer, { isInside in hover(card: isInside) })
            }
        ).onChange(of: stated, initial: true) { _, stated in place = stated.map { $0 ? anchor.frame : nil } ?? place }.onChange(of: anchor.settledFrame) { _, frame in
            place = place.flatMap { place in followsPointer && frame != place ? nil : frame }
        }.onChange(of: events) { _, mask in monitor = mask.isEmpty ? nil : EventMonitor.local(matching: mask, watch) }.onChange(of: place != nil) { _, isOpen in settle(isOpen: isOpen) }.onDisappear {
            place = nil
            monitor = nil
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
    }

    private func watch(_ event: NSEvent) -> NSEvent? {
        let interrupted = event.type == .keyDown || event.window === anchor.window
        place = interrupted ? nil : place
        session.reset(interrupted: interrupted)
        return event
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func tooltip<Card: View>(
        placement: (@MainActor (CGRect) -> PanelPlacement)? = { .anchored(rect: $0) }, dwell: HoverDwell = .tooltip, overlay: Overlay = Overlay(.tooltip) { $0.replacementTransition = .cut },
        isPresented: Binding<Bool>? = nil, interruptions: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel], insets: EdgeInsets? = nil,
        role: Typography.Role = .caption, @ContentBuilder content: @escaping @MainActor () -> Card
    ) -> some View {
        modifier(TooltipModifier(overlay: overlay, placement: placement, dwell: dwell, isPresented: isPresented, interruptions: interruptions, insets: insets, role: role, card: content))
    }
}
