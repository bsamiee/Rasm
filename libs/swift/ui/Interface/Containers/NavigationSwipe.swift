private import AppKit
public import CoreFoundation
internal import Desktop
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct NavigationSwipe: Equatable {
    let direction: NavigationDirection
    let distance: CGFloat
    let sign: CGFloat
    var travelled: CGFloat

    static func starting(_ delta: CGVector, over distance: CGFloat, layoutDirection: LayoutDirection, canStep: (NavigationDirection) -> Bool) -> Self? {
        let direction: NavigationDirection = (delta.dx > 0) == (layoutDirection == .leftToRight) ? .back : .forward
        return abs(delta.dx) > abs(delta.dy) && canStep(direction) ? Self(direction: direction, distance: max(1, distance), sign: delta.dx > 0 ? 1 : -1, travelled: delta.dx) : nil
    }

    var offset: CGFloat { sign * CGFloat(RubberBand.standard.clampedOffset(travelled * sign, within: 0...distance, dimension: distance)) }

    var completes: Bool { travelled * sign >= distance / 2 }

    func moved(by delta: CGFloat) -> Self {
        var next = self
        next.travelled += delta
        return next
    }
}

private struct NavigationSwipeModifier: ViewModifier {
    let distance: CGFloat
    let canStep: @MainActor (NavigationDirection) -> Bool
    let step: @MainActor (NavigationDirection) -> Void

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme.motion) private var motion
    @State private var swipe: NavigationSwipe?

    func body(content: Content) -> some View {
        let shown = motionPolicy.permitsMotion ? swipe?.offset ?? 0 : 0
        content.offset(x: layoutDirection == .leftToRight ? shown : -shown).onRoutedWheel(receive)
    }

    private func receive(_ delivery: WheelDelivery) -> Bool {
        switch (delivery, swipe) {
        case (.packet(let wheel, let native, _, .some), _):
            let isOffered = NSEvent.isSwipeTrackingFromScrollEventsEnabled && wheel.timing.stage != .impulse && !Self.scrolls(under: native, by: wheel.delta.dx)
            swipe = isOffered ? NavigationSwipe.starting(wheel.delta, over: distance, layoutDirection: layoutDirection, canStep: canStep) : nil
            return swipe != nil
        case (.packet(let wheel, _, _, nil), let current?):
            let moved = current.moved(by: wheel.delta.dx)
            switch (wheel.timing.stage, moved.completes) {
            case (.gesture(.began), _), (.gesture(.changed), _): swipe = moved
            case (.gesture(.ended), true):
                swipe = nil
                step(moved.direction)
            case (.gesture(.ended), false), (_, _): settle()
            }
            return true
        case (.packet, nil): return false
        case (.interrupted, _):
            settle()
            return false
        }
    }

    private func settle() { withAnimation(motion.animation(.snappy, policy: motionPolicy)) { swipe = nil } }

    private static func scrolls(under event: NSEvent, by distance: CGFloat) -> Bool {
        let hit = event.window?.contentView.flatMap { view in view.hitTest((unsafe view.superview)?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow) }
        return hit.map { hit in sequence(first: hit) { view in unsafe view.superview }.contains { view in (view as? NSScrollView)?.hasContent(toward: distance) == true } } ?? false
    }
}

extension NSScrollView {
    fileprivate func hasContent(toward distance: CGFloat) -> Bool {
        let (visible, document) = (documentVisibleRect, documentView?.frame ?? .zero)
        return distance > 0 ? visible.minX > document.minX + 1 : visible.maxX < document.maxX - 1
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func swipeNavigation(over distance: CGFloat = 200, canStep: @escaping @MainActor (NavigationDirection) -> Bool, step: @escaping @MainActor (NavigationDirection) -> Void) -> some View {
        modifier(NavigationSwipeModifier(distance: distance, canStep: canStep, step: step))
    }
}
