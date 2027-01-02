private import AppKit
public import CoreFoundation
internal import Desktop
internal import Foundation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct NavigationSwipe: Equatable {
    static let defaultThreshold: CGFloat = 0.5

    let direction: NavigationDirection
    let distance: CGFloat
    let sign: CGFloat
    let threshold: CGFloat
    var travelled: CGFloat

    var offset: CGFloat { sign * CGFloat(RubberBand.standard.clampedOffset(travelled * sign, within: 0...distance, dimension: distance)) }
    var completes: Bool { travelled * sign >= distance * threshold }

    static func starting(_ delta: CGVector, over distance: CGFloat, threshold: CGFloat = defaultThreshold, layoutDirection: LayoutDirection, canStep: (NavigationDirection) -> Bool) -> Self? {
        let direction: NavigationDirection = (delta.dx > 0) == (layoutDirection == .leftToRight) ? .back : .forward
        let starts = distance.positiveFinite != nil && abs(delta.dx) > abs(delta.dy) && canStep(direction)
        return starts ? Self(direction: direction, distance: distance, sign: delta.dx > 0 ? 1 : -1, threshold: min(1, threshold.positiveFinite ?? defaultThreshold), travelled: delta.dx) : nil
    }

    consuming func moved(by delta: CGFloat) -> Self {
        travelled += delta
        return self
    }
}

struct NavigationSwipeModifier: ViewModifier {
    var distance: CGFloat?
    var revision: UUID?
    var allowsNavigation = true
    let canStep: @MainActor (NavigationDirection) -> Bool
    let step: @MainActor (NavigationDirection) -> Void

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.theme.motion) private var motion
    @Environment(\.navigationSwipeDistance) private var preferredDistance
    @Environment(\.navigationSwipeThreshold) private var threshold

    @State private var swipe: (revision: UUID?, motion: NavigationSwipe)?
    @State private var width: CGFloat = 0

    private var acceptsInput: Bool { allowsNavigation && isEnabled }

    func body(content: Content) -> some View {
        let shown = acceptsInput && motionPolicy.permitsMotion && swipe?.revision == revision ? swipe?.motion.offset ?? 0 : 0
        content.offset(x: layoutDirection == .leftToRight ? shown : -shown).onGeometryChange(for: CGFloat.self, of: \.size.width) { measured in width = measured }.onRoutedWheel(
            isEnabled: allowsNavigation, receive
        ).onChange(of: revision) { settle() }.onChange(of: layoutDirection) { settle() }.onChange(of: acceptsInput) { settle() }.onDisappear { swipe = nil }
    }

    private func receive(_ delivery: WheelDelivery) -> Bool {
        switch (delivery, swipe) {
        case (.packet(let wheel, _, _, _), _) where wheel.timing.stage == .impulse: return false
        case (.packet(let wheel, let native, _, .some), _):
            let isOffered = acceptsInput && NSEvent.isSwipeTrackingFromScrollEventsEnabled && !Self.scrolls(under: native, by: wheel.delta.dx)
            let span = distance?.positiveFinite ?? preferredDistance?.positiveFinite ?? width
            let motion = isOffered ? NavigationSwipe.starting(wheel.delta, over: span, threshold: threshold, layoutDirection: layoutDirection, canStep: canStep) : nil
            swipe = motion.map { (revision, $0) }
            return swipe != nil
        case (.packet(let wheel, _, _, nil), let current?) where current.revision == revision && acceptsInput:
            let moved = current.motion.moved(by: wheel.delta.dx)
            switch wheel.timing.stage {
            case .gesture(.began), .gesture(.changed): swipe = (revision, moved)
            case .gesture(.ended) where moved.completes && canStep(moved.direction):
                settle()
                step(moved.direction)
            case .gesture(.ended), .gesture(.cancelled), .momentum, .impulse, .preview, .ignored: settle()
            }
            return true
        case (.packet, nil): return false
        case (.interrupted, _), (.packet, .some):
            settle()
            return false
        }
    }

    private func settle() { withAnimation(motion.animation(.snappy, policy: motionPolicy)) { swipe = nil } }

    private static func scrolls(under event: NSEvent, by distance: CGFloat) -> Bool {
        event.hitView?.ancestry.contains { view in (view as? NSScrollView)?.hasContent(toward: distance) == true } == true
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
    @Entry public var navigationSwipeThreshold: CGFloat = NavigationSwipe.defaultThreshold
}

extension View {
    public func swipeNavigation(over distance: CGFloat? = nil, canStep: @escaping @MainActor (NavigationDirection) -> Bool, step: @escaping @MainActor (NavigationDirection) -> Void) -> some View {
        modifier(NavigationSwipeModifier(distance: distance, canStep: canStep, step: step))
    }
}
