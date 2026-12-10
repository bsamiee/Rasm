internal import Appearance
public import CoreGraphics
internal import Pointer
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MarqueeState<ID: Hashable & Sendable>: Equatable, Sendable {
    public let origin: CGPoint
    public let current: CGPoint
    public let baselineSelection: Set<ID>
    public let modifiers: EventModifiers

    public init(
        origin: CGPoint,
        current: CGPoint,
        baselineSelection: Set<ID> = [],
        modifiers: EventModifiers = [],
    ) {
        self.origin = origin
        self.current = current
        self.baselineSelection = baselineSelection
        self.modifiers = modifiers
    }

    public var rect: CGRect {
        CGRect(
            x: min(origin.x, current.x),
            y: min(origin.y, current.y),
            width: abs(current.x - origin.x),
            height: abs(current.y - origin.y),
        )
    }

    public func resolvedSelection(in items: [(id: ID, frame: CGRect)]) -> Set<ID> {
        let bounds = rect
        let hitIDs = Set(items.lazy.filter { item in item.frame.intersects(bounds) }.map(\.id))
        return switch (modifiers.contains(.command), modifiers.contains(.shift)) {
            case (true, _): baselineSelection.symmetricDifference(hitIDs)
            case (false, true): baselineSelection.union(hitIDs)
            case (false, false): hitIDs
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func marqueeSelection<ID: Hashable & Sendable>(
        selection: Binding<Set<ID>>,
        itemFrames: @escaping @MainActor () -> [(id: ID, frame: CGRect)],
        coordinateSpace: some CoordinateSpaceProtocol = .local,
        isEnabled: Bool = true,
        shouldBegin: (@MainActor (CGPoint) -> Bool)? = nil,
    ) -> some View {
        modifier(
            MarqueeSelectionModifier(
                selection: selection,
                itemFrames: itemFrames,
                coordinateSpace: coordinateSpace,
                isEnabled: isEnabled,
                shouldBegin: shouldBegin,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MarqueeSelectionModifier<ID: Hashable & Sendable, Space: CoordinateSpaceProtocol>: ViewModifier {
    @Binding var selection: Set<ID>
    let itemFrames: @MainActor () -> [(id: ID, frame: CGRect)]
    let coordinateSpace: Space
    let isEnabled: Bool
    let shouldBegin: (@MainActor (CGPoint) -> Bool)?

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.theme) private var theme
    @State private var marquee: MarqueeState<ID>?

    func body(content: Content) -> some View {
        let activeEnabled = isEnabled && environmentEnabled
        let rect = marquee?.rect ?? .zero
        content
            .pointerDrag(
                Drag.Configuration(minimumDistance: 3, axisLock: .free, button: .left, isCancellableByScrollGesture: false, cancelsOnEscape: true),
                coordinateSpace: coordinateSpace,
                isEnabled: activeEnabled,
                shouldBegin: shouldBegin,
                onTransition: handleDrag,
            )
            .overlay(alignment: .topLeading) {
                if marquee != nil, !rect.isEmpty {
                    Rectangle()
                        .fill(theme.colors[.highlight])
                        .overlay {
                            Rectangle()
                                .strokeBorder(theme.colors.accent, lineWidth: max(1, pixelLength))
                        }
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private func handleDrag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample) {
            case (.active, let sample?), (.ended, let sample?):
                let baseline = marquee?.baselineSelection ?? selection
                let updated = MarqueeState(
                    origin: sample.startLocation,
                    current: sample.location,
                    baselineSelection: baseline,
                    modifiers: sample.modifiers,
                )
                marquee = transition.phase == .active ? updated : nil
                selection = updated.resolvedSelection(in: itemFrames())
            case (.cancelled, _):
                let baseline = marquee?.baselineSelection
                marquee = nil
                if let baseline { selection = baseline }
            case (.idle, _), (.pending, _), (.active, nil), (.ended, nil):
                break
        }
    }
}
