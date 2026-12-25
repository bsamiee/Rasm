internal import AppKit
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
    let label = ScreenAnchor()
    let card = ScreenAnchor()
    private var presence = HoverPresence.awaited
    private var monitors: [EventMonitor] = []
    private var deliveries: [MouseMoveDelivery] = []
    private var exit: Task<Void, Never>?
    private var hold: HoverSession.Hold?

    isolated deinit { exit?.cancel() }

    func follow(in session: HoverSession, exitDelay: Duration, close: @escaping @MainActor () -> Void) {
        hold = session.hold()
        monitors = [
            EventMonitor.local(matching: .mouseMoved) { [weak self] event in
                self?.settle(after: exitDelay, close)
                return event
            }, EventMonitor.global(matching: .mouseMoved) { [weak self] _ in self?.settle(after: exitDelay, close) }
        ]
        settle(after: exitDelay, close)
    }

    func settle(after exitDelay: Duration, _ close: @escaping @MainActor () -> Void) {
        deliveries = [label.window, card.window].compactMap(\.self).map(MouseMoveDelivery.acquire)
        let frames: [CGRect] = [label.frame, card.window?.frame].compactMap(\.self)
        let region = frames.reduce(CGRect.null) { region, frame in region.union(frame) }
        presence = presence.next(isInside: region.contains(NSEvent.mouseLocation))
        switch (presence, exit) {
        case (.left, nil):
            exit = Task { @MainActor in
                switch await Result(catching: { () async throws(any Error) in try await Task.sleep(for: exitDelay) }) {
                case .success: close()
                case .failure: break
                }
            }
        case (.left, .some): break
        case (.awaited, let pending), (.inside, let pending):
            pending?.cancel()
            exit = nil
        }
    }

    func end() {
        exit?.cancel()
        (presence, monitors, deliveries, exit, hold) = (.awaited, [], [], nil, nil)
    }
}

private struct HoverPopoverModifier<Card: View>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.hoverSession) private var shared
    @State private var own = HoverSession()
    @State private var pointer = HoverCardPointer()
    @State private var isPresented = false

    let dwell: HoverDwell
    let arrowEdge: Edge?
    let maxWidth: CGFloat
    let card: () -> Card

    func body(content: Content) -> some View {
        let session = shared ?? own
        let settle: @MainActor () -> Void = { pointer.settle(after: dwell.exitDelay) { isPresented = false } }
        let label = Button {
            isPresented = true
        } label: {
            content
        }.buttonStyle(.plain).background { ScreenAnchorProbe(anchor: pointer.label) }
        return label.onHoverIntent(dwell: { HoverDwell(enterDelay: session.dwell(dwell).enterDelay) }, isEnabled: true) { isInside in
            isPresented = isPresented || isInside
            (isPresented ? settle : nil)?()
        }.popover(isPresented: $isPresented, arrowEdge: arrowEdge) {
            FittedLayout(maxWidth: maxWidth, maxHeight: nil) { VStack(alignment: .leading) { card() }.padding(theme.spacing.md) }.background { ScreenAnchorProbe(anchor: pointer.card) }.onHover { _ in
                settle()
            }
        }.onChange(of: isPresented) { _, isOpen in
            switch isOpen {
            case true: pointer.follow(in: session, exitDelay: dwell.exitDelay) { isPresented = false }
            case false: pointer.end()
            }
        }.onDisappear {
            isPresented = false
            pointer.end()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func hoverPopover<Card: View>(
        dwell: HoverDwell = HoverDwell(enterDelay: .milliseconds(250)), arrowEdge: Edge? = nil, maxWidth: CGFloat = 300, @ContentBuilder content: @escaping () -> Card
    ) -> some View { modifier(HoverPopoverModifier(dwell: dwell, arrowEdge: arrowEdge, maxWidth: maxWidth, card: content)) }
}
