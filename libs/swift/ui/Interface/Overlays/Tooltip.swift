internal import AppKit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class ScreenAnchor {
    fileprivate(set) var isAttached = false
    @ObservationIgnored fileprivate weak var view: NSView?

    var window: NSWindow? { view.flatMap { view in unsafe view.window } }

    var frame: CGRect? { view.flatMap { view in (unsafe view.window).map { window in window.convertToScreen(view.convert(view.bounds, to: nil)) } } }
}

struct ScreenAnchorProbe: NSViewRepresentable {
    final class Probe: NSView {
        weak var anchor: ScreenAnchor?

        override func hitTest(_: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            Task { @MainActor [weak anchor] in anchor?.isAttached = anchor?.window != nil }
        }
    }

    let anchor: ScreenAnchor

    func makeNSView(context _: Context) -> Probe {
        let probe = Probe()
        (probe.anchor, anchor.view) = (anchor, probe)
        return probe
    }

    func updateNSView(_: Probe, context _: Context) {}
}

private struct TooltipCard<Content: View>: View {
    @Environment(\.theme) private var theme

    let content: @MainActor () -> Content

    var body: some View { content().font(theme.typography.caption).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs) }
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
    let card: @MainActor () -> Card

    func body(content: Content) -> some View {
        let followsPointer = isPresented == nil
        let stated = isPresented.map { $0.wrappedValue && anchor.isAttached }
        let label = content.background { ScreenAnchorProbe(anchor: anchor) }.onHoverIntent(dwell: { session.dwell(dwell) }, isEnabled: followsPointer, { isInside in hover(label: isInside) })
        return label.overlay(
            placed, item: $place, id: { _ in true }, onEnd: { _ in isPresented?.wrappedValue = false },
            content: { _ in TooltipCard(content: card).onHoverIntent(dwell: { HoverDwell(exitDelay: dwell.exitDelay) }, isEnabled: followsPointer, { isInside in hover(card: isInside) }) }
        ).onChange(of: stated, initial: true) { _, stated in
            switch stated {
            case let shows?: place = shows ? anchor.frame : nil
            case nil: break
            }
        }.onChange(of: place != nil) { _, isOpen in settle(isOpen: isOpen) }.onDisappear {
            place = nil
            settle(isOpen: false)
        }
    }

    private var session: HoverSession { shared ?? own }

    private var placed: Overlay {
        Overlay(overlay) { overlay in
            switch (overlay.placement, place) {
            case (.panel(let profile, _, let size), let place?): overlay.placement = .panel(profile, at: .anchored(rect: place, edge: edge), size: size)
            case (.panel, nil), (.window, _), (.inline, _): break
            }
        }
    }

    private func hover(label: Bool? = nil, card: Bool? = nil) {
        hovered = (label ?? hovered.label, card ?? hovered.card)
        place = hovered.label || hovered.card ? place ?? anchor.frame : nil
    }

    private func settle(isOpen: Bool) {
        switch (isOpen, isPresented) {
        case (false, _): (hovered, hold, monitor) = ((false, false), nil, nil)
        case (true, .some): hold = session.hold()
        case (true, nil):
            hold = session.hold()
            monitor = EventMonitor.local(matching: Self.interruptions) { event in
                switch event.type {
                case .keyDown: interrupt()
                case _ where event.window === anchor.window: interrupt()
                default: break
                }
                return event
            }
        }
    }

    private func interrupt() {
        place = nil
        session.reset()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func tooltip<Card: View>(
        edge: Edge = .bottom, dwell: HoverDwell = .tooltip, overlay: Overlay = .tooltip, isPresented: Binding<Bool>? = nil, @ContentBuilder content: @escaping @MainActor () -> Card
    ) -> some View { modifier(TooltipModifier(overlay: overlay, edge: edge, dwell: dwell, isPresented: isPresented, card: content)) }
}
