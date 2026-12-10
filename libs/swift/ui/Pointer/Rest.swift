public import CoreGraphics
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct Rest: Equatable, Sendable {
    public let threshold: CGFloat
    public private(set) var origin: CGPoint?

    public var isSuppressed: Bool { origin != nil }

    public init(threshold: CGFloat = 2) {
        self.threshold = threshold.isFinite ? max(0, threshold) : 2
    }

    public func evaluating(_ point: CGPoint) -> (accepted: Bool, next: Self) {
        guard point.isFinite else { return (false, self) }
        guard let origin else { return (true, self) }
        guard hypot(point.x - origin.x, point.y - origin.y) > threshold else { return (false, self) }
        var next = self
        next.origin = nil
        return (true, next)
    }

    public mutating func suppress(at point: CGPoint) {
        guard point.isFinite else { return }
        origin = point
    }

    public mutating func accepts(_ point: CGPoint) -> Bool {
        let (accepted, next) = evaluating(point)
        self = next
        return accepted
    }

    public mutating func reset() {
        origin = nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onRestFilteredHover(
        threshold: CGFloat = 2,
        coordinateSpace: some CoordinateSpaceProtocol = .local,
        suppress: Bool = false,
        perform: @escaping @MainActor (HoverPhase) -> Void,
    ) -> some View {
        modifier(RestFilteredHoverModifier(threshold: threshold, coordinateSpace: coordinateSpace, suppress: suppress, perform: perform))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct RestFilteredHoverModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    @MainActor
    private final class Tracker {
        var rest: Rest
        var lastPoint: CGPoint?
        var isActive = false

        init(threshold: CGFloat) {
            rest = Rest(threshold: threshold)
        }

        func updateThreshold(_ threshold: CGFloat) {
            var updated = Rest(threshold: threshold)
            guard rest.threshold != updated.threshold else { return }
            if let previousOrigin = rest.origin { updated.suppress(at: previousOrigin) }
            rest = updated
        }

        func handleHover(_ phase: HoverPhase, isEnabled: Bool, suppress: Bool, perform: @MainActor (HoverPhase) -> Void) {
            guard isEnabled else {
                reset(perform: perform)
                return
            }
            switch phase {
                case .active(let point):
                    lastPoint = point
                    guard !suppress else {
                        rest.suppress(at: point)
                        endIfNeeded(perform: perform)
                        return
                    }
                    guard rest.accepts(point) else { return }
                    isActive = true
                    perform(.active(point))
                case .ended:
                    reset(perform: perform)
            }
        }

        func suppressCurrent(perform: @MainActor (HoverPhase) -> Void) {
            if let lastPoint { rest.suppress(at: lastPoint) }
            endIfNeeded(perform: perform)
        }

        func reset(perform: @MainActor (HoverPhase) -> Void) {
            lastPoint = nil
            rest.reset()
            endIfNeeded(perform: perform)
        }

        private func endIfNeeded(perform: @MainActor (HoverPhase) -> Void) {
            guard isActive else { return }
            isActive = false
            perform(.ended)
        }
    }

    let threshold: CGFloat
    let coordinateSpace: Space
    let suppress: Bool
    let perform: @MainActor (HoverPhase) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var tracker: Tracker

    init(
        threshold: CGFloat,
        coordinateSpace: Space,
        suppress: Bool,
        perform: @escaping @MainActor (HoverPhase) -> Void,
    ) {
        self.threshold = threshold
        self.coordinateSpace = coordinateSpace
        self.suppress = suppress
        self.perform = perform
        _tracker = State(initialValue: Tracker(threshold: threshold))
    }

    func body(content: Content) -> some View {
        content
            .onContinuousHover(coordinateSpace: coordinateSpace) { phase in
                tracker.handleHover(phase, isEnabled: isEnabled, suppress: suppress, perform: perform)
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { tracker.reset(perform: perform) }
            }
            .onChange(of: threshold) { _, updated in
                tracker.updateThreshold(updated)
            }
            .onChange(of: suppress) { _, suppressed in
                if suppressed { tracker.suppressCurrent(perform: perform) }
            }
            .onDisappear {
                tracker.reset(perform: perform)
            }
    }
}
