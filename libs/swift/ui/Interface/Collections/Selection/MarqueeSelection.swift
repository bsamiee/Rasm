internal import Color
public import CoreGraphics
internal import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct MarqueeSelection<ID: Hashable & Sendable, Space: CoordinateSpaceProtocol>: ViewModifier {
    private struct Session {
        let baseline: Set<ID>
        let accepted: Set<ID>
        var rect = CGRect.zero
    }

    @Binding var selection: Set<ID>

    let intersections: @MainActor (CGRect) -> Set<ID>
    let coordinateSpace: Space
    let minimumDistance: CGFloat
    let isEnabled: Bool
    let shouldBegin: (@MainActor (Contact) -> Bool)?

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.theme) private var theme

    @State private var session: Session?

    func body(content: Content) -> some View {
        let enabled = isEnabled && environmentEnabled
        content.pointerDrag(
            Drag.Configuration(minimumDistance: minimumDistance, isCancellableByScrollGesture: false, scrollsAtEdges: true), coordinateSpace: coordinateSpace, isEnabled: enabled, shouldBegin: begin,
            onTransition: drag
        ).overlay {
            GeometryReader { proxy in
                session.flatMap { session in proxy.local(session.rect, in: coordinateSpace) }.map { rect in
                    Rectangle().fill(theme.colors[.highlight]).hairlineBorder(theme.colors.accent, in: Rectangle()).frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                }
            }.environment(\.layoutDirection, .leftToRight).allowsHitTesting(false).accessibilityHidden(true)
        }.onChange(of: selection) { session = selection == session?.accepted ? session : nil }.onChange(of: enabled, revert).onDisappear(perform: revert)
    }

    private func begin(_ contact: Contact) -> Bool {
        let admitted = shouldBegin?(contact) != false
        session = admitted ? Session(baseline: selection, accepted: selection) : session
        return admitted
    }

    private func drag(_ transition: Drag.Transition) {
        switch (transition.phase, session, transition.sample) {
        case (.active, let held?, let sample?) where held.accepted == selection: session = select(sample, over: held.baseline)
        case (.ended, let held?, let sample?) where held.accepted == selection:
            session = nil
            select(sample, over: held.baseline)
        case (.cancelled, _, _), (.ended, _, nil): revert()
        case (.active, _, _), (.ended, _, _): session = nil
        case (.idle, _, _), (.pending, _, _): ()
        }
    }

    @discardableResult private func select(_ sample: Drag.Sample, over baseline: Set<ID>) -> Session {
        let (start, end) = (sample.startLocation, sample.location)
        let rect = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y).standardized
        $selection.commit(baseline.selecting(intersections(rect), modifiers: sample.modifiers))
        return Session(baseline: baseline, accepted: selection, rect: rect)
    }

    private func revert() {
        let ended = session.take()
        $selection.commit(ended.flatMap { ended in ended.accepted == selection ? ended.baseline : nil } ?? selection)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func marqueeSelection<ID: Hashable & Sendable>(
        selection: Binding<Set<ID>>, intersections: @escaping @MainActor (CGRect) -> Set<ID>, coordinateSpace: some CoordinateSpaceProtocol = .local, minimumDistance: CGFloat = 3,
        isEnabled: Bool = true, shouldBegin: (@MainActor (Contact) -> Bool)? = nil
    ) -> some View {
        modifier(
            MarqueeSelection(selection: selection, intersections: intersections, coordinateSpace: coordinateSpace, minimumDistance: minimumDistance, isEnabled: isEnabled, shouldBegin: shouldBegin))
    }
}

extension Set {
    func selecting(_ hits: Self, modifiers: EventModifiers) -> Self {
        switch modifiers.intersection([.command, .shift]) {
        case []: hits
        case .shift: union(hits)
        default: symmetricDifference(hits)
        }
    }
}

extension GeometryProxy {
    fileprivate func local(_ rect: CGRect, in space: some CoordinateSpaceProtocol) -> CGRect? {
        let frame = frame(in: space)
        let isDrawn = !rect.isEmpty && frame.size.isPositiveFinite && size.isPositiveFinite
        return isDrawn ? rect.offsetBy(dx: -frame.minX, dy: -frame.minY).applying(CGAffineTransform(scaleX: size.width / frame.width, y: size.height / frame.height)) : nil
    }
}
