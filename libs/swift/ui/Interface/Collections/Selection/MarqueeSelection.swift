public import CoreGraphics
internal import Pointer
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MarqueeState<ID: Hashable & Sendable>: Equatable, Sendable {
    public let origin: CGPoint
    public let current: CGPoint
    public let baselineSelection: Set<ID>
    public let modifiers: EventModifiers

    public init(origin: CGPoint, current: CGPoint, baselineSelection: Set<ID> = [], modifiers: EventModifiers = []) {
        self.origin = origin
        self.current = current
        self.baselineSelection = baselineSelection
        self.modifiers = modifiers
    }

    public var rect: CGRect { CGRect(x: min(origin.x, current.x), y: min(origin.y, current.y), width: abs(current.x - origin.x), height: abs(current.y - origin.y)) }

    public func resolvedSelection(in items: [(id: ID, frame: CGRect)]) -> Set<ID> {
        let bounds = rect
        let hitIDs = Set(items.lazy.filter { item in item.frame.intersects(bounds) }.map(\.id))
        return combine(hits: hitIDs)
    }

    public func resolvedSelection(in index: SpatialIndex<ID>, filter: (SpatialEntry<ID>) -> Bool = { _ in true }) -> Set<ID> {
        let bounds = rect
        let hits = index.entriesIntersecting(bounds).compactMap { entry in entry.bounds.intersects(bounds) && filter(entry) ? entry.id : nil }
        let hitIDs = Set(hits)
        return combine(hits: hitIDs)
    }

    private func combine(hits hitIDs: Set<ID>) -> Set<ID> {
        switch (modifiers.contains(.command), modifiers.contains(.shift)) {
        case (true, _): baselineSelection.symmetricDifference(hitIDs)
        case (false, true): baselineSelection.union(hitIDs)
        case (false, false): hitIDs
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
        selection: Binding<Set<ID>>, spatialIndex: @escaping @MainActor () -> SpatialIndex<ID>, isSelectable: @escaping @MainActor (SpatialEntry<ID>) -> Bool = { _ in true },
        coordinateSpace: some CoordinateSpaceProtocol = .local, minimumDistance: CGFloat = 3, isEnabled: Bool = true, shouldBegin: (@MainActor (CGPoint) -> Bool)? = nil
    ) -> some View {
        modifier(
            MarqueeSelectionModifier(
                selection: selection, source: .index(spatialIndex, isSelectable), coordinateSpace: coordinateSpace, minimumDistance: minimumDistance, isEnabled: isEnabled,
                shouldBegin: shouldBegin))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MarqueeSelectionModifier<ID: Hashable & Sendable, Space: CoordinateSpaceProtocol>: ViewModifier {
    enum Source {
        case frames(@MainActor () -> [(id: ID, frame: CGRect)])
        case index(@MainActor () -> SpatialIndex<ID>, @MainActor (SpatialEntry<ID>) -> Bool)
    }

    @Binding var selection: Set<ID>
    let source: Source
    let coordinateSpace: Space
    let minimumDistance: CGFloat
    let isEnabled: Bool
    let shouldBegin: (@MainActor (CGPoint) -> Bool)?

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.theme) private var theme
    @State private var marquee: MarqueeState<ID>?
    @State private var cachedIndex: (signature: Int, index: SpatialIndex<ID>)?

    func body(content: Content) -> some View {
        let activeEnabled = isEnabled && environmentEnabled
        content.pointerDrag(
            Drag.Configuration(minimumDistance: minimumDistance, axisLock: .free, button: .left, isCancellableByScrollGesture: false, cancelsOnEscape: true), coordinateSpace: coordinateSpace,
            isEnabled: activeEnabled, shouldBegin: shouldBegin, onTransition: handleDrag
        ).overlay(alignment: .topLeading) {
            marquee.map(\.rect).flatMap { rect in rect.isEmpty ? nil : rect }.map { rect in
                Rectangle().fill(theme.colors[.highlight]).hairlineBorder(theme.colors.accent, in: Rectangle()).frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }.onChange(of: activeEnabled) { _, enabled in
            switch enabled {
            case false:
                marquee = nil
                cachedIndex = nil
            case true: break
            }
        }.onDisappear {
            marquee = nil
            cachedIndex = nil
        }
    }

    private func handleDrag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?), (.ended, let sample?):
            let baseline = marquee?.baselineSelection ?? selection
            let updated = MarqueeState(origin: sample.startLocation, current: sample.location, baselineSelection: baseline, modifiers: sample.modifiers)
            marquee = transition.phase == .active ? updated : nil
            selection = resolve(updated)
            switch transition.phase {
            case .ended: cachedIndex = nil
            default: break
            }
        case (.cancelled, _):
            cachedIndex = nil
            switch marquee.take() {
            case let state?: selection = state.baselineSelection
            case nil: break
            }
        case (.ended, nil):
            marquee = nil
            cachedIndex = nil
        case (.idle, _), (.pending, _), (.active, nil): break
        }
    }

    private func resolve(_ state: MarqueeState<ID>) -> Set<ID> {
        switch source {
        case .index(let provide, let filter):
            return state.resolvedSelection(in: provide(), filter: filter)
        case .frames(let provide):
            let items = provide()
            let signature = items.reduce(into: Hasher()) { hasher, item in
                hasher.combine(item.id)
                hasher.combine(item.frame.origin.x.bitPattern)
                hasher.combine(item.frame.origin.y.bitPattern)
                hasher.combine(item.frame.size.width.bitPattern)
                hasher.combine(item.frame.size.height.bitPattern)
            }.finalize()
            let index: SpatialIndex<ID> =
                switch cachedIndex {
                case let cached? where cached.signature == signature: cached.index
                default:
                    {
                        let built = SpatialIndex(items.lazy.map { (id: $0.id, bounds: $0.frame) })
                        cachedIndex = (signature, built)
                        return built
                    }()
                }
            return state.resolvedSelection(in: index)
        }
    }
}
