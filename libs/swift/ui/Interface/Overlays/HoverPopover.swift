internal import AppKit
internal import Clocks
public import CoreGraphics
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum HoverState: Equatable, Sendable {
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
    @MainActor @MemberwiseInit(.fileprivate) fileprivate final class Bridge {
        let monitors: [EventMonitor]
        let deliveries: [MouseMoveDelivery]
        let exit: Task<Void, any Error>

        isolated deinit { exit.cancel() }
    }

    let label = ScreenAnchor()
    let card = ScreenAnchor()
    private var hoverState = HoverState.awaited
    private var hold: HoverSession.Hold?
    private var bridge: Bridge?

    func sync(_ presentation: Binding<Bool>, in session: HoverSession, exitDelay: Duration, on clock: any Clock<Duration>, at location: @escaping @MainActor @Sendable () -> CGPoint) {
        let pointer = location()
        let isInside = label.frame?.contains(pointer) == true || card.window?.frame.contains(pointer) == true
        let isOpen = presentation.wrappedValue
        hold = isOpen ? hold ?? session.hold() : nil
        hoverState = isOpen ? hoverState.next(isInside: isInside) : .awaited
        let settle: @MainActor () -> Void = { [weak self] in self?.sync(presentation, in: session, exitDelay: exitDelay, on: clock, at: location) }
        bridge =
            hoverState == .left
            ? bridge
                ?? Bridge(
                    monitors: EventMonitor.everywhere(matching: .mouseMoved) { _ in settle() }, deliveries: Set([label.window, card.window].compactMap(\.self)).map(MouseMoveDelivery.acquire),
                    exit: Task { @MainActor [weak self] in
                        try await clock.sleep(for: exitDelay)
                        try Task.checkCancellation()
                        self?.reset()
                        presentation.wrappedValue = false
                    }) : nil
    }

    func reset() { (hoverState, hold, bridge) = (.awaited, nil, nil) }
}

private struct HoverPopoverModifier<Card: View>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.hoverSession) private var shared
    @Environment(\.hoverLocation) private var location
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
        let settle: @MainActor () -> Void = { [weak pointer, clock, location, delay = dwell.exitDelay] in pointer?.sync(presentation, in: session, exitDelay: delay, on: clock, at: location) }
        source(content, presentation).windowAnchor(pointer.label.follow).onHoverIntent(dwell: { HoverDwell(enterDelay: session.dwell(dwell).enterDelay) }, isEnabled: true) { isInside in
            presentation.commit(presentation.wrappedValue || isInside)
            settle()
        }.popover(isPresented: presentation, attachmentAnchor: attachment, arrowEdge: arrowEdge) {
            let layout = FittedContent.bounded(width: maxWidth ?? .points(theme.panels.popoverIdealWidth), height: maxHeight)
            layout { VStack(alignment: alignment) { card() }.padding(padding ?? theme.spacing.sm) }.windowAnchor(pointer.card.follow).onHover { _ in settle() }
        }.onChange(of: presentation.wrappedValue, initial: true) { settle() }.onDisappear {
            isOpen = false
            pointer.reset()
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
