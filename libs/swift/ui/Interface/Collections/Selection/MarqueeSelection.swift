internal import Color
public import CoreGraphics
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct MarqueeState<ID: Hashable & Sendable>: Equatable, Sendable {
    let origin: CGPoint
    let current: CGPoint
    var baselineSelection: Set<ID> = []
    var modifiers: EventModifiers = []

    var rect: CGRect { CGRect(origin: origin, size: .zero).union(CGRect(origin: current, size: .zero)) }

    func resolvedSelection(in index: SpatialIndex<ID>, filter: (SpatialIndex<ID>.Entry) -> Bool = { _ in true }) -> Set<ID> {
        let bounds = rect
        let hitIDs = Set(index.entries(intersecting: bounds).compactMap { entry in entry.bounds.intersects(bounds) && filter(entry) ? entry.id : nil })
        return switch modifiers.intersection([.command, .shift]) {
        case []: hitIDs
        case .shift: baselineSelection.union(hitIDs)
        default: baselineSelection.symmetricDifference(hitIDs)
        }
    }
}

private struct MarqueeSelectionModifier<ID: Hashable & Sendable, Space: CoordinateSpaceProtocol>: ViewModifier {
    enum Source {
        case frames(@MainActor () -> [(id: ID, frame: CGRect)])
        case index(@MainActor () -> SpatialIndex<ID>, @MainActor (SpatialIndex<ID>.Entry) -> Bool)
    }

    @Binding var selection: Set<ID>
    let source: Source
    let coordinateSpace: Space
    let minimumDistance: CGFloat
    let isEnabled: Bool
    let shouldBegin: (@MainActor (CGPoint) -> Bool)?

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.theme) private var theme
    @State private var marquee: (state: MarqueeState<ID>, index: SpatialIndex<ID>?)?

    func body(content: Content) -> some View {
        let activeEnabled = isEnabled && environmentEnabled
        content.pointerDrag(
            Drag.Configuration(minimumDistance: minimumDistance, axisLock: .free, button: .left, isCancellableByScrollGesture: false, cancelsOnEscape: true, scrollsAtEdges: true),
            coordinateSpace: coordinateSpace, isEnabled: activeEnabled, shouldBegin: shouldBegin, onTransition: handleDrag
        ).overlay {
            SwiftUI.Color.clear.overlay(alignment: .topLeading) {
                marquee.map(\.state.rect).flatMap { rect in rect.isEmpty ? nil : rect }.map { rect in
                    Rectangle().fill(theme.colors[.highlight]).hairlineBorder(theme.colors.accent, in: Rectangle()).frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                }
            }.environment(\.layoutDirection, .leftToRight).allowsHitTesting(false).accessibilityHidden(true)
        }.onChange(of: activeEnabled) { marquee = nil }.onDisappear { marquee = nil }
    }

    private func handleDrag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?), (.ended, let sample?):
            let baseline = marquee?.state.baselineSelection ?? selection
            let updated = MarqueeState(origin: sample.startLocation, current: sample.location, baselineSelection: baseline, modifiers: sample.modifiers)
            let resolved = resolve(updated)
            marquee = transition.phase == .active ? (updated, resolved.index) : nil
            $selection.commit(resolved.selection)
        case (.cancelled, _): $selection.commit(marquee.take()?.state.baselineSelection ?? selection)
        case (.ended, nil): marquee = nil
        case (.idle, _), (.pending, _), (.active, nil): break
        }
    }

    private func resolve(_ state: MarqueeState<ID>) -> (selection: Set<ID>, index: SpatialIndex<ID>?) {
        switch source {
        case .index(let provide, let filter): return (state.resolvedSelection(in: provide(), filter: filter), nil)
        case .frames(let provide):
            let index = marquee?.index ?? SpatialIndex(provide().lazy.map { (id: $0.id, bounds: $0.frame) })
            return (state.resolvedSelection(in: index), index)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func marqueeSelection<ID: Hashable & Sendable>(
        selection: Binding<Set<ID>>, itemFrames: @escaping @MainActor () -> [(id: ID, frame: CGRect)], coordinateSpace: some CoordinateSpaceProtocol = .local, minimumDistance: CGFloat = 3,
        isEnabled: Bool = true, shouldBegin: (@MainActor (CGPoint) -> Bool)? = nil
    ) -> some View {
        modifier(
            MarqueeSelectionModifier(
                selection: selection, source: .frames(itemFrames), coordinateSpace: coordinateSpace, minimumDistance: minimumDistance, isEnabled: isEnabled, shouldBegin: shouldBegin))
    }

    public func marqueeSelection<ID: Hashable & Sendable>(
        selection: Binding<Set<ID>>, spatialIndex: @escaping @MainActor () -> SpatialIndex<ID>, isSelectable: @escaping @MainActor (SpatialIndex<ID>.Entry) -> Bool = { _ in true },
        coordinateSpace: some CoordinateSpaceProtocol = .local, minimumDistance: CGFloat = 3, isEnabled: Bool = true, shouldBegin: (@MainActor (CGPoint) -> Bool)? = nil
    ) -> some View {
        modifier(
            MarqueeSelectionModifier(
                selection: selection, source: .index(spatialIndex, isSelectable), coordinateSpace: coordinateSpace, minimumDistance: minimumDistance, isEnabled: isEnabled, shouldBegin: shouldBegin))
    }
}
