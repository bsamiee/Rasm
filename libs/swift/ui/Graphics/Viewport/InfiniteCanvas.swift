internal import AppKit
internal import CoreGraphics
public import Effects
internal import Foundation
internal import Interaction
internal import Motion
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct InfiniteCanvas<Content: View, Background: View>: View {
    @Binding private var viewport: CanvasViewport
    @GestureState private var isNavigating = false
    @State private var navigation: (origin: CanvasViewport, preview: CanvasViewport?)?
    @State private var velocityEstimator = VelocityEstimator()
    @State private var inertia: (origin: CanvasViewport, curve: DecelerationCurve, startedAt: TimeInterval)?
    @State private var wheelSequence = CanvasWheelSequence.idle
    @State private var globalOrigin: CGPoint = .zero
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.motionPolicy) private var motionPolicy
    private let content: Content
    private let background: (CanvasViewport) -> Background
    private let isNavigationEnabled: Bool

    public init(
        viewport: Binding<CanvasViewport>,
        isNavigationEnabled: Bool = true,
        @ViewBuilder background: @escaping (CanvasViewport) -> Background,
        @ViewBuilder content: () -> Content,
    ) {
        _viewport = viewport
        self.isNavigationEnabled = isNavigationEnabled
        self.background = background
        self.content = content()
    }

    public var body: some View {
        let navigable = isNavigationEnabled && isEnabled
        let allowsInertia = navigable && motionPolicy == .system && !renderActivity.isPaused
        let isCoasting = allowsInertia && inertia != nil && !isNavigating

        TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: !isCoasting)) { timeline in
            let activeViewport = resolvedViewport(at: timeline.date.timeIntervalSinceReferenceDate, navigable: navigable)
            CanvasPlacementLayout(viewport: activeViewport) { content }
                .environment(\.canvasPlacementViewport, activeViewport)
                .background {
                    Color.clear
                        .overlay { background(activeViewport) }
                        .contentShape(.interaction, Rectangle())
                        .gesture(navigationGesture, isEnabled: navigable)
                }
                .onWheelScroll { event in
                    navigable && !isNavigating && handleScroll(event)
                }
                .onChange(of: timeline.date) { _, date in
                    advanceInertia(at: date.timeIntervalSinceReferenceDate, allowsInertia: allowsInertia)
                }
        }
        .coordinateSpace(CanvasCoordinateSpace.named)
        .layoutDirectionBehavior(.fixed)
        .contentShape(Rectangle())
        .clipped()
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            globalOrigin = frame.origin
            viewport.resize(to: frame.size, backingScale: displayScale)
        }
        .onChange(of: displayScale) { _, scale in
            viewport.resize(to: viewport.viewportSize, backingScale: scale)
        }
        .onChange(of: isNavigating) { _, active in
            if !active {
                navigation = nil
                velocityEstimator.reset()
            } else {
                inertia = nil
            }
        }
        .onChange(of: navigable) { _, enabled in
            if !enabled {
                navigation?.preview = nil
                inertia = nil
                velocityEstimator.reset()
            }
        }
        .onChange(of: viewport) { _, updated in
            if navigation?.origin != updated { navigation?.preview = nil }
        }
    }

    private var activePreview: CanvasViewport? {
        navigation?.origin == viewport ? navigation?.preview : nil
    }

    private func resolvedViewport(at timestamp: TimeInterval, navigable: Bool) -> CanvasViewport {
        if navigable, isNavigating, let preview = activePreview {
            return preview
        }
        if navigable, let inertia {
            let elapsed = max(0, timestamp - inertia.startedAt)
            var projected = inertia.origin
            projected.pan(by: inertia.curve.displacement(at: elapsed))
            return projected
        }
        return viewport
    }

    private var navigationGesture: some Gesture {
        MagnifyGesture()
            .exclusively(
                before: DragGesture(
                    coordinateSpace: CanvasCoordinateSpace.named,
                    inputKinds: [.directTouch, .pointer],
                )
            )
            .updating($isNavigating) { _, active, transaction in
                transaction.disablesAnimations = true
                active = true
            }
            .onChanged { value in
                guard navigation == nil || activePreview != nil else { return }
                let origin = navigation?.origin ?? viewport
                if case .second(let pan) = value {
                    velocityEstimator.record(location: pan.location, timestamp: pan.time.timeIntervalSinceReferenceDate)
                }
                navigation = (origin, navigated(by: value, from: origin))
            }
            .onEnded { value in
                let capturedVelocity = velocityEstimator.velocity
                velocityEstimator.reset()
                defer { navigation = nil }
                guard isNavigationEnabled, isEnabled, activePreview != nil, let navigation else { return }
                let settled = navigated(by: value, from: navigation.origin)
                viewport = settled
                if case .second(let pan) = value, motionPolicy == .system, !renderActivity.isPaused {
                    let curve = DecelerationCurve(initialVelocity: capturedVelocity)
                    if curve.duration > 0 {
                        inertia = (settled, curve, pan.time.timeIntervalSinceReferenceDate)
                    }
                }
            }
    }

    private func advanceInertia(at timestamp: TimeInterval, allowsInertia: Bool) {
        guard let active = inertia else { return }
        guard allowsInertia else {
            inertia = nil
            return
        }
        let elapsed = max(0, timestamp - active.startedAt)
        var next = active.origin
        next.pan(by: active.curve.displacement(at: elapsed))
        viewport = next
        if elapsed >= active.curve.duration {
            inertia = nil
        }
    }

    private func navigated(
        by value: ExclusiveGesture<MagnifyGesture, DragGesture>.Value,
        from origin: CanvasViewport,
    ) -> CanvasViewport {
        var result = origin
        switch value {
            case .first(let pinch):
                result.zoom(by: pinch.magnification, anchoredAt: pinch.startLocation)
            case .second(let pan):
                result.pan(by: pan.translation)
        }
        return result
    }

    private func handleScroll(_ event: NSEvent) -> Bool {
        guard isEnabled, isNavigationEnabled,
            let mode = wheelSequence.route(event.phase, momentumPhase: event.momentumPhase, modifiers: event.modifierFlags)
        else { return false }
        inertia = nil
        let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        let vertical = event.scrollingDeltaY * unit
        let current = viewport
        var next = current
        switch mode {
            case .pan:
                next.pan(by: CGSize(width: event.scrollingDeltaX * unit, height: vertical))
            case .zoom:
                let anchor =
                    event.window.map { window in
                        let windowPoint =
                            window.contentView.map { contentView in
                                let point = contentView.convert(event.locationInWindow, from: nil)
                                return contentView.isFlipped ? point : CGPoint(x: point.x, y: contentView.bounds.height - point.y)
                            } ?? CGPoint(x: event.locationInWindow.x, y: window.frame.height - event.locationInWindow.y)
                        return CGPoint(x: windowPoint.x - globalOrigin.x, y: windowPoint.y - globalOrigin.y)
                    } ?? CGPoint(x: current.viewportSize.width / 2, y: current.viewportSize.height / 2)
                let deviceDelta = event.isDirectionInvertedFromDevice ? -vertical : vertical
                next.zoom(by: exp(deviceDelta / 100), anchoredAt: anchor)
        }
        if next != current { viewport = next }
        return true
    }
}

public struct CanvasDotGrid: View {
    private let viewport: CanvasViewport
    private let pattern: AntiAliasedPatternsAndGrids.Pattern
    private let spacing: CGFloat
    private let minimumSpacing: CGFloat
    private let diameter: CGFloat
    private let strokeWidth: CGFloat
    private let color: Color
    private let opacity: CGFloat

    public init(
        viewport: CanvasViewport,
        pattern: AntiAliasedPatternsAndGrids.Pattern = .dots,
        spacing: CGFloat = 24,
        minimumSpacing: CGFloat = 12,
        diameter: CGFloat = 2,
        strokeWidth: CGFloat = 1,
        color: Color = .secondary,
        opacity: CGFloat = 0.45,
    ) {
        self.viewport = viewport
        self.pattern = pattern
        self.spacing = spacing
        self.minimumSpacing = minimumSpacing
        self.diameter = diameter
        self.strokeWidth = strokeWidth
        self.color = color
        self.opacity = opacity
    }

    public var body: some View {
        let step = resolvedStep
        let radius = min(diameter, step) / 2
        let phaseX = phaseOffset(origin: viewport.offset.x, step: step)
        let phaseY = phaseOffset(origin: viewport.offset.y, step: step)

        Color.clear
            .padding(-step)
            .offset(x: phaseX, y: phaseY)
            .surfaceEffect(
                AntiAliasedPatternsAndGrids(
                    pattern: pattern,
                    spacing: step,
                    strokeWidth: strokeWidth,
                    dotRadius: radius,
                    color: color,
                    opacity: opacity,
                )
            )
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var resolvedStep: CGFloat {
        let base = spacing * viewport.scale
        guard base.isFinite, base > 0, minimumSpacing.isFinite, minimumSpacing >= 1 else {
            return max(4, spacing)
        }
        let exponent = minimumSpacing.exponent + (minimumSpacing.significand > base.significand ? 1 : 0)
        let step = CGFloat(sign: .plus, exponent: max(base.exponent, exponent), significand: base.significand)
        return step.isFinite ? max(4, step) : max(4, minimumSpacing)
    }

    private func phaseOffset(origin: CGFloat, step: CGFloat) -> CGFloat {
        guard origin.isFinite, step.isFinite, step > 0 else { return 0 }
        let remainder = origin.truncatingRemainder(dividingBy: step)
        return remainder < 0 ? remainder + step : remainder
    }
}
