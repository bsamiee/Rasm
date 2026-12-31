internal import Color
public import CoreGraphics
internal import Desktop
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct MarqueeSelection<ID: Hashable & Sendable, Space: CoordinateSpaceProtocol, Layout: Equatable>: ViewModifier {
    enum Source {
        case frames(@MainActor () -> [(id: ID, frame: CGRect)])
        case intersections(@MainActor (CGRect) -> Set<ID>)

        @MainActor func hits(in rect: CGRect, using index: SpatialIndex<ID>?) -> (Set<ID>, SpatialIndex<ID>?) {
            switch self {
            case .frames(let frames):
                let cached = index ?? SpatialIndex(frames().lazy.map { (id: $0.id, bounds: $0.frame) })
                return (cached.ids(intersecting: rect), cached)
            case .intersections(let query): return (query(rect), nil)
            }
        }
    }

    private struct Session {
        let baseline: Set<ID>
        let accepted: Set<ID>
        var rect: CGRect?
        var index: SpatialIndex<ID>?
    }

    @Binding var selection: Set<ID>

    let source: Source
    let coordinateSpace: Space
    let minimumDistance: CGFloat
    let isEnabled: Bool
    let shouldBegin: (@MainActor (Contact) -> Bool)?
    let layout: Layout

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.theme) private var theme

    @State private var session: Session?

    func body(content: Content) -> some View {
        let enabled = isEnabled && environmentEnabled
        content.pointerDrag(
            Drag.Configuration(minimumDistance: minimumDistance, isCancellableByScrollGesture: false, scrollsAtEdges: true), coordinateSpace: coordinateSpace, isEnabled: enabled, shouldBegin: begin,
            onTransition: drag
        ).overlay(alignment: .topLeading) {
            session?.rect.map { bounds in
                Group {
                    switch coordinateSpace.coordinateSpace {
                    case .local: highlight(bounds)
                    default: GeometryReader { proxy in proxy.local(bounds, in: coordinateSpace).map(highlight) }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).environment(\.layoutDirection, .leftToRight).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.onChange(of: selection) { session = selection == session?.accepted ? session : nil }.onChange(of: enabled, revert).onChange(of: layout, revert).onDisappear(perform: revert)
    }

    private func highlight(_ rect: CGRect) -> some View {
        let shape = theme.surfaceShape(.control)
        return shape.fill(theme.colors[.highlight]).selectionCue(true, in: shape, prominence: .always).frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
    }

    private func begin(_ contact: Contact) -> Bool {
        let admitted = shouldBegin?(contact) != false
        session = admitted ? Session(baseline: selection, accepted: selection) : session
        return admitted
    }

    private func drag(_ transition: Drag.Transition) {
        let current = session.flatMap { $0.accepted == selection ? $0 : nil }
        switch (transition.phase, current, transition.sample) {
        case (.active, let held?, let sample?), (.ended, let held?, let sample?):
            let (start, end) = (sample.startLocation, sample.location)
            let rect = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y).standardized
            let (hits, index) = source.hits(in: rect, using: held.index)
            $selection.commit(held.baseline.selecting(hits, modifiers: sample.modifiers))
            session = transition.phase == .active ? Session(baseline: held.baseline, accepted: selection, rect: rect.isEmpty ? nil : rect, index: index) : nil
        case (.cancelled, _, _), (.ended, _, nil): revert()
        case (.active, _, _), (.ended, _, _): session = nil
        case (.idle, _, _), (.pending, _, _): ()
        }
    }

    private func revert() {
        let ended = session.take()
        $selection.commit(ended.flatMap { ended in ended.accepted == selection ? ended.baseline : nil } ?? selection)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func marqueeSelection<ID: Hashable & Sendable>(
        selection: Binding<Set<ID>>, itemFrames: @escaping @MainActor () -> [(id: ID, frame: CGRect)], coordinateSpace: some CoordinateSpaceProtocol = .local, minimumDistance: CGFloat = 3,
        isEnabled: Bool = true, shouldBegin: (@MainActor (Contact) -> Bool)? = nil
    ) -> some View {
        modifier(
            MarqueeSelection(
                selection: selection, source: .frames(itemFrames), coordinateSpace: coordinateSpace, minimumDistance: minimumDistance, isEnabled: isEnabled, shouldBegin: shouldBegin,
                layout: coordinateSpace.coordinateSpace))
    }

    public func marqueeSelection<ID: Hashable & Sendable>(
        selection: Binding<Set<ID>>, spatialIndex: @escaping @MainActor () -> SpatialIndex<ID>, isSelectable: @escaping @MainActor (SpatialIndex<ID>.Entry) -> Bool = { _ in true },
        coordinateSpace: some CoordinateSpaceProtocol = .local, minimumDistance: CGFloat = 3, isEnabled: Bool = true, shouldBegin: (@MainActor (Contact) -> Bool)? = nil
    ) -> some View {
        marqueeSelection(
            selection: selection, intersections: { rect in spatialIndex().ids(intersecting: rect, where: isSelectable) }, coordinateSpace: coordinateSpace, minimumDistance: minimumDistance,
            isEnabled: isEnabled, shouldBegin: shouldBegin)
    }

    public func marqueeSelection<ID: Hashable & Sendable>(
        selection: Binding<Set<ID>>, intersections: @escaping @MainActor (CGRect) -> Set<ID>, coordinateSpace: some CoordinateSpaceProtocol = .local, minimumDistance: CGFloat = 3,
        isEnabled: Bool = true, shouldBegin: (@MainActor (Contact) -> Bool)? = nil
    ) -> some View {
        modifier(
            MarqueeSelection(
                selection: selection, source: .intersections(intersections), coordinateSpace: coordinateSpace, minimumDistance: minimumDistance, isEnabled: isEnabled, shouldBegin: shouldBegin,
                layout: coordinateSpace.coordinateSpace))
    }
}

extension Set {
    package func selecting(_ hits: Self, modifiers: EventModifiers) -> Self {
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
        let isDrawn = frame.size.isPositiveFinite && size.isPositiveFinite
        return isDrawn ? rect.offsetBy(dx: -frame.minX, dy: -frame.minY).applying(CGAffineTransform(scaleX: size.width / frame.width, y: size.height / frame.height)) : nil
    }
}
