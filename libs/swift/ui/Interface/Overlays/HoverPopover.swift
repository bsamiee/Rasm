internal import AppKit
internal import Clocks
public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum HoverPresence: Equatable, Sendable {
    case awaited
    case inside
    case left

    func next(isInside: Bool) -> Self {
        switch (self, isInside) {
        case (_, true): .inside
        case (.awaited, false): .awaited
        case (.inside, false), (.left, false): .left
        }
    }
}

@MainActor private final class HoverCardPointer {
    private struct Bridge {
        let monitors: [EventMonitor]
        let deliveries: [MouseMoveDelivery]
        let exit: Task<Void, any Error>
    }

    let label = ScreenAnchor()
    let card = ScreenAnchor()
    private var presence = HoverPresence.awaited
    private var hold: HoverSession.Hold?
    private var bridge: Bridge?

    isolated deinit { bridge?.exit.cancel() }

    func open(in session: HoverSession) { hold = hold ?? session.hold() }

    func settle(after exitDelay: Duration, on clock: any Clock<Duration>, _ close: @escaping @MainActor () -> Void) {
        let pointer = NSEvent.mouseLocation
        let isInside = label.frame?.contains(pointer) == true || card.window?.frame.contains(pointer) == true
        presence = presence.next(isInside: isInside)
        switch (presence, bridge) {
        case (.left, nil):
            let settle = { @MainActor [weak self] in self?.settle(after: exitDelay, on: clock, close) }
            bridge = Bridge(
                monitors: EventMonitor.everywhere(matching: .mouseMoved) { _ in settle() }, deliveries: Set([label.window, card.window].compactMap(\.self)).map(MouseMoveDelivery.acquire),
                exit: Task { @MainActor [weak self] in
                    try await clock.sleep(for: exitDelay)
                    try Task.checkCancellation()
                    self?.end()
                    close()
                })
        case (.left, .some): ()
        case (.awaited, _), (.inside, _): bridge.take()?.exit.cancel()
        }
    }

    func end() {
        bridge.take()?.exit.cancel()
        (presence, hold) = (.awaited, nil)
    }
}

private struct HoverPopoverModifier<Card: View>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.hoverSession) private var shared
    @Environment(\.continuousClock) private var clock

    @State private var own = HoverSession()
    @State private var pointer = HoverCardPointer()
    @State private var isOpen = false

    let dwell: HoverDwell
    let stated: Binding<Bool>?
    let attachment: PopoverAttachmentAnchor
    let arrowEdge: Edge?
    let maxWidth: Extent?
    let maxHeight: Extent?
    let alignment: HorizontalAlignment
    let padding: CGFloat?
    let card: () -> Card

    func body(content: Content) -> some View {
        let session = shared ?? own
        let presentation = stated ?? $isOpen
        let settle = { @MainActor [weak pointer, clock, delay = dwell.exitDelay] in (presentation.wrappedValue ? pointer : nil)?.settle(after: delay, on: clock) { presentation.wrappedValue = false } }
        source(content, presentation).windowAnchor(pointer.label.follow).onHoverIntent(dwell: { HoverDwell(enterDelay: session.dwell(dwell).enterDelay) }, isEnabled: true) { isInside in
            presentation.commit(presentation.wrappedValue || isInside)
            settle()
        }.popover(isPresented: presentation, attachmentAnchor: attachment, arrowEdge: arrowEdge) {
            let layout = FittedContent.bounded(width: maxWidth ?? .points(theme.panels.popoverIdealWidth), height: maxHeight)
            layout { VStack(alignment: alignment) { card() }.padding(padding ?? theme.spacing.sm) }.windowAnchor(pointer.card.follow).onHover { _ in settle() }
        }.onChange(of: presentation.wrappedValue, initial: true) { _, isShown in
            (isShown ? { pointer.open(in: session) } : pointer.end)()
            settle()
        }.onDisappear {
            isOpen = false
            pointer.end()
        }
    }

    @ContentBuilder private func source(_ content: Content, _ presentation: Binding<Bool>) -> some View {
        switch stated {
        case .some: content
        case nil:
            Button {
                presentation.wrappedValue = true
            } label: {
                content
            }.buttonStyle(.plain)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func hoverPopover<Card: View>(
        isPresented: Binding<Bool>? = nil, dwell: HoverDwell = HoverDwell(enterDelay: .milliseconds(250)), attachmentAnchor: PopoverAttachmentAnchor = .rect(.bounds), arrowEdge: Edge? = nil,
        maxWidth: Extent? = nil, maxHeight: Extent? = nil, alignment: HorizontalAlignment = .leading, padding: CGFloat? = nil, @ContentBuilder content: @escaping () -> Card
    ) -> some View {
        modifier(
            HoverPopoverModifier(
                dwell: dwell, stated: isPresented, attachment: attachmentAnchor, arrowEdge: arrowEdge, maxWidth: maxWidth, maxHeight: maxHeight, alignment: alignment, padding: padding, card: content))
    }
}
