private import AppKit
public import CoreFoundation
internal import Desktop
internal import Foundation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct NavigationSwipe: Equatable {
    let direction: NavigationDirection
    let distance: CGFloat
    let sign: CGFloat
    var travelled: CGFloat
    var threshold: CGFloat = 0.5

    var offset: CGFloat { sign * CGFloat(RubberBand.standard.clampedOffset(travelled * sign, within: 0...distance, dimension: distance)) }
    var completes: Bool { travelled * sign >= distance * threshold }

    static func starting(_ delta: CGVector, over distance: CGFloat, layoutDirection: LayoutDirection, canStep: (NavigationDirection) -> Bool) -> Self? {
        let direction: NavigationDirection = (delta.dx > 0) == (layoutDirection == .leftToRight) ? .back : .forward
        return abs(delta.dx) > abs(delta.dy) && canStep(direction) ? Self(direction: direction, distance: max(1, distance), sign: delta.dx > 0 ? 1 : -1, travelled: delta.dx) : nil
    }

    func moved(by delta: CGFloat) -> Self {
        var next = self
        next.travelled += delta
        return next
    }
}

struct NavigationSwipeTarget: Equatable {
    var mount: UUID?
    var pages: [ObjectIdentifier] = []
}

struct NavigationSwipeModifier: ViewModifier {
    var distance: CGFloat?
    let target: NavigationSwipeTarget?
    let canStep: @MainActor (NavigationDirection) -> Bool
    let step: @MainActor (NavigationDirection) -> Void

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme.motion) private var motion
    @Environment(\.navigationSwipeDistance) private var preferredDistance
    @Environment(\.navigationSwipeThreshold) private var threshold

    @State private var swipe: NavigationSwipe?
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        let shown = motionPolicy.permitsMotion ? swipe?.offset ?? 0 : 0
        content.offset(x: layoutDirection == .leftToRight ? shown : -shown).onGeometryChange(for: CGFloat.self, of: \.size.width) { measured in width = measured }.onRoutedWheel(receive).onChange(
            of: isEnabled ? target : nil
        ) { settle() }.onChange(of: layoutDirection) { settle() }
    }

    private func receive(_ delivery: WheelDelivery) -> Bool {
        switch (delivery, swipe) {
        case (.packet(let wheel, _, _, _), _) where wheel.timing.stage == .impulse: return false
        case (.packet(let wheel, let native, _, .some), _):
            let isOffered = isEnabled && target != nil && NSEvent.isSwipeTrackingFromScrollEventsEnabled && !Self.scrolls(under: native, by: wheel.delta.dx)
            let span = distance?.positiveFinite ?? preferredDistance?.positiveFinite ?? width
            swipe = isOffered && span > 0 ? NavigationSwipe.starting(wheel.delta, over: span, layoutDirection: layoutDirection, canStep: canStep) : nil
            swipe?.threshold = min(1, threshold.positiveFinite ?? 0.5)
            return swipe != nil
        case (.packet(let wheel, _, _, nil), let current?):
            let moved = current.moved(by: wheel.delta.dx)
            switch wheel.timing.stage {
            case .gesture(.began), .gesture(.changed): swipe = moved
            case .gesture(.ended) where isEnabled && target != nil && moved.completes:
                settle()
                (canStep(moved.direction) ? step : nil)?(moved.direction)
            default: settle()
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
        event.hitView.map { hit in sequence(first: hit) { view in unsafe view.superview }.contains { view in (view as? NSScrollView)?.hasContent(toward: distance) == true } } ?? false
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSScrollView {
    fileprivate func hasContent(toward distance: CGFloat) -> Bool {
        let clip = contentView
        let start = clip.constrainBoundsRect(clip.bounds)
        let next = clip.constrainBoundsRect(start.offsetBy(dx: distance > 0 ? -start.width : start.width, dy: 0))
        return distance > 0 ? next.minX < start.minX : distance < 0 && next.minX > start.minX
    }
}

extension EnvironmentValues {
    @Entry public var navigationSwipeDistance: CGFloat?
    @Entry public var navigationSwipeThreshold: CGFloat = 0.5
}

extension View {
    public func swipeNavigation(over distance: CGFloat? = nil, canStep: @escaping @MainActor (NavigationDirection) -> Bool, step: @escaping @MainActor (NavigationDirection) -> Void) -> some View {
        modifier(NavigationSwipeModifier(distance: distance, target: NavigationSwipeTarget(), canStep: canStep, step: step))
    }
}
