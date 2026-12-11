internal import Appearance
internal import AppKit
public import CoreGraphics
public import Effects
internal import Foundation
internal import Interaction
public import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CanvasGridPolicy: Equatable, Sendable {
    public let pattern: FieldEffect.GridPattern
    public let spacing: CGFloat
    public let minimumSpacing: CGFloat
    public let diameter: CGFloat
    public let strokeWidth: CGFloat
    public let color: Color?
    public let opacity: CGFloat
    public let pixelGridMinimumZoom: CGFloat

    public init(
        pattern: FieldEffect.GridPattern = .dots,
        spacing: CGFloat = 24,
        minimumSpacing: CGFloat = 12,
        diameter: CGFloat = 2,
        strokeWidth: CGFloat = 1,
        color: Color? = nil,
        opacity: CGFloat = 0.45,
        pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom,
    ) {
        self.pattern = pattern
        self.spacing = spacing
        self.minimumSpacing = minimumSpacing
        self.diameter = diameter
        self.strokeWidth = strokeWidth
        self.color = color
        self.opacity = opacity
        self.pixelGridMinimumZoom =
            pixelGridMinimumZoom.isFinite && pixelGridMinimumZoom > 0
            ? pixelGridMinimumZoom : CanvasViewport.defaultPixelGridMinimumZoom
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct InfiniteCanvas<Content: View, Background: View>: View {
    @Binding private var viewport: CanvasViewport
    @GestureState private var isNavigating = false
    @State private var navigation: (origin: CanvasViewport, preview: CanvasViewport?)?
    @State private var velocityFilter = PointerVelocityFilter()
    @State private var inertia: (origin: CanvasViewport, curve: DecelerationCurve, startedAt: TimeInterval)?
    @State private var wheelSequence = CanvasWheelSequence.idle
    @State private var windowFrame: CGRect = .zero
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.motionPolicy) private var motionPolicy

    private let contentBounds: CGRect?
    private let fitMargin: CGFloat
    private let maximumFitScale: CGFloat
    private let rubberBand: RubberBand?
    private let isNavigationEnabled: Bool
    private let background: (CanvasViewport) -> Background
    private let content: (CanvasViewport) -> Content

    public init(
        viewport: Binding<CanvasViewport>,
        contentBounds: CGRect? = nil,
        fitMargin: CGFloat = 0,
        maximumFitScale: CGFloat = 1,
        rubberBand: RubberBand? = nil,
        isNavigationEnabled: Bool = true,
        @ContentBuilder background: @escaping (CanvasViewport) -> Background,
        @ContentBuilder content: @escaping (CanvasViewport) -> Content,
    ) {
        _viewport = viewport
        self.contentBounds = contentBounds
        self.fitMargin = fitMargin
        self.maximumFitScale = maximumFitScale
        self.rubberBand = rubberBand
        self.isNavigationEnabled = isNavigationEnabled
        self.background = background
        self.content = content
    }

    public var body: some View {
        let navigable = isNavigationEnabled && isEnabled
        let allowsInertia = navigable && motionPolicy == .system && !renderActivity.isPaused
        let isCoasting = allowsInertia && inertia != nil && !isNavigating

        canvasBody(navigable: navigable, allowsInertia: allowsInertia, isCoasting: isCoasting)
            .coordinateSpace(CanvasCoordinateSpace.named)
            .layoutDirectionBehavior(.fixed)
            .contentShape(Rectangle())
            .clipped()
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                windowFrame = frame
                viewport.resize(
                    to: frame.size,
                    backingScale: displayScale,
                    contentBounds: contentBounds,
                    margin: fitMargin,
                    maximumFitScale: maximumFitScale,
                )
            }
            .onChange(of: displayScale) { _, scale in
                viewport.resize(
                    to: viewport.viewportSize,
                    backingScale: scale,
                    contentBounds: contentBounds,
                    margin: fitMargin,
                    maximumFitScale: maximumFitScale,
                )
            }
            .onChange(of: isNavigating) { _, active in
                if !active {
                    navigation = nil
                    velocityFilter.reset()
                } else {
                    inertia = nil
                }
            }
            .onChange(of: navigable) { _, enabled in
                if !enabled {
                    navigation?.preview = nil
                    inertia = nil
                    velocityFilter.reset()
                }
            }
            .onChange(of: viewport) { _, updated in
                if navigation?.origin != updated { navigation?.preview = nil }
            }
    }

    @ViewBuilder
    private func canvasBody(navigable: Bool, allowsInertia: Bool, isCoasting: Bool) -> some View {
        if isCoasting {
            TimelineView(.animation(minimumInterval: renderActivity.frameInterval)) { timeline in
                let active = resolvedViewport(at: timeline.date.timeIntervalSinceReferenceDate, navigable: navigable)
                canvasStage(for: active, navigable: navigable)
                    .onChange(of: timeline.date) { _, date in
                        advanceInertia(at: date.timeIntervalSinceReferenceDate, allowsInertia: allowsInertia)
                    }
            }
        } else {
            let active = navigable && isNavigating ? (activePreview ?? viewport) : viewport
            canvasStage(for: active, navigable: navigable)
        }
    }

    private func canvasStage(for activeViewport: CanvasViewport, navigable: Bool) -> some View {
        CanvasPlacementLayout(viewport: activeViewport) { content(activeViewport) }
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
            if let contentBounds { projected.clampOffset(to: contentBounds, rubberBand: rubberBand) }
            return projected
        }
        return viewport
    }

    private var navigationGesture: some Gesture {
        MagnifyGesture()
            .simultaneously(with: RotateGesture())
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
                    _ = velocityFilter.sample(location: pan.location, timestamp: pan.time.timeIntervalSinceReferenceDate)
                }
                navigation = (origin, navigated(by: value, from: origin, settleBounds: false))
            }
            .onEnded { value in
                let capturedVelocity = velocityFilter.velocity
                velocityFilter.reset()
                defer { navigation = nil }
                guard isNavigationEnabled, isEnabled, activePreview != nil, let navigation else { return }
                let settled = navigated(by: value, from: navigation.origin, settleBounds: true)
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
        if let contentBounds { next.clampOffset(to: contentBounds, rubberBand: elapsed < active.curve.duration ? rubberBand : nil) }
        viewport = next
        if elapsed >= active.curve.duration {
            inertia = nil
        }
    }

    private func navigated(
        by value: ExclusiveGesture<SimultaneousGesture<MagnifyGesture, RotateGesture>, DragGesture>.Value,
        from origin: CanvasViewport,
        settleBounds: Bool,
    ) -> CanvasViewport {
        var result = origin
        switch value {
            case .first(let combined):
                let center = CGPoint(x: origin.viewportSize.width / 2, y: origin.viewportSize.height / 2)
                let anchor = combined.first?.startLocation ?? center
                if let pinch = combined.first {
                    result.zoom(by: pinch.magnification, anchoredAt: anchor)
                }
                if let twist = combined.second {
                    result.rotate(by: twist.rotation, anchoredAt: anchor)
                }
            case .second(let pan):
                result.pan(by: pan.translation)
        }
        if let contentBounds {
            result.clampOffset(to: contentBounds, rubberBand: settleBounds ? nil : rubberBand)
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
                if let contentBounds { next.clampOffset(to: contentBounds) }
            case .zoom:
                let anchor = localAnchor(for: event, fallbackSize: current.viewportSize)
                let deviceDelta = event.isDirectionInvertedFromDevice ? -vertical : vertical
                next.zoom(by: exp(deviceDelta / 100), anchoredAt: anchor)
                if let contentBounds { next.clampOffset(to: contentBounds) }
        }
        if next != current { viewport = next }
        return true
    }

    private func localAnchor(for event: NSEvent, fallbackSize: CGSize) -> CGPoint {
        guard let window = event.window, let contentView = window.contentView else {
            return CGPoint(x: fallbackSize.width / 2, y: fallbackSize.height / 2)
        }
        let point = contentView.convert(event.locationInWindow, from: nil)
        let topLeft = contentView.isFlipped ? point : CGPoint(x: point.x, y: contentView.bounds.height - point.y)
        let localX = min(max(topLeft.x - windowFrame.minX, 0), max(fallbackSize.width, 0))
        let localY = min(max(topLeft.y - windowFrame.minY, 0), max(fallbackSize.height, 0))
        return CGPoint(x: localX, y: localY)
    }
}

public struct CanvasDotGrid: View {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private let viewport: CanvasViewport
    private let policy: CanvasGridPolicy

    public init(viewport: CanvasViewport, policy: CanvasGridPolicy = CanvasGridPolicy()) {
        self.viewport = viewport
        self.policy = policy
    }

    public var body: some View {
        let isPixelGrid = viewport.scale >= policy.pixelGridMinimumZoom
        let step = isPixelGrid ? max(4, viewport.scale) : resolvedStep
        let activePattern: FieldEffect.GridPattern = isPixelGrid ? .grid : policy.pattern
        let radius = min(policy.diameter, step) / 2
        let phaseX = phaseOffset(origin: viewport.offset.x, step: step)
        let phaseY = phaseOffset(origin: viewport.offset.y, step: step)
        let resolvedColor = policy.color ?? theme.colors.border.color(for: colorScheme, contrast: contrast).swiftUIColor

        GeometryReader { proxy in
            Color.clear
                .frame(width: proxy.size.width + step * 2, height: proxy.size.height + step * 2)
                .offset(x: phaseX - step, y: phaseY - step)
                .surfaceEffect(
                    FieldEffect.patternGrid(
                        pattern: activePattern,
                        spacing: step,
                        strokeWidth: policy.strokeWidth,
                        dotRadius: radius,
                        color: resolvedColor,
                        opacity: policy.opacity,
                    )
                )
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var resolvedStep: CGFloat {
        let base = policy.spacing * viewport.scale
        guard base.isFinite, base > 0, policy.minimumSpacing.isFinite, policy.minimumSpacing >= 1 else {
            return max(4, policy.spacing)
        }
        let exponent = policy.minimumSpacing.exponent + (policy.minimumSpacing.significand > base.significand ? 1 : 0)
        let step = CGFloat(sign: .plus, exponent: max(base.exponent, exponent), significand: base.significand)
        return step.isFinite ? max(4, step) : max(4, policy.minimumSpacing)
    }

    private func phaseOffset(origin: CGFloat, step: CGFloat) -> CGFloat {
        guard origin.isFinite, step.isFinite, step > 0 else { return 0 }
        let remainder = origin.truncatingRemainder(dividingBy: step)
        return remainder < 0 ? remainder + step : remainder
    }
}

public struct CanvasZoomControls: View {
    @Environment(\.theme) private var theme
    @Binding private var viewport: CanvasViewport
    private let bounds: CGRect
    private let contentBounds: CGRect?
    private let presets: [CGFloat]
    private let stepFactor: CGFloat

    public init(
        viewport: Binding<CanvasViewport>,
        bounds: CGRect,
        contentBounds: CGRect? = nil,
        presets: [CGFloat] = [0.5, 1.0, 2.0],
        stepFactor: CGFloat = 1.25,
    ) {
        _viewport = viewport
        self.bounds = bounds
        self.contentBounds = contentBounds
        self.presets = presets
        self.stepFactor = stepFactor.isFinite && stepFactor > 1 ? stepFactor : 1.25
    }

    public var body: some View {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let validPresets = presets.filter(viewport.scaleRange.contains)
        GlassEffectContainer(spacing: theme.spacing.sm) {
            ControlGroup {
                Button(LocalizedStringResource("Zoom Out", bundle: .module), systemImage: "minus.magnifyingglass") {
                    viewport.zoom(by: 1 / stepFactor, anchoredAt: center)
                }
                .labelStyle(.iconOnly)
                .disabled(viewport.scale <= viewport.scaleRange.lowerBound)

                if contentBounds != nil || !validPresets.isEmpty {
                    Menu {
                        if let contentBounds {
                            Button(LocalizedStringResource("Zoom to Fit", bundle: .module), systemImage: "arrow.up.left.and.arrow.down.right") {
                                viewport.fit(contentBounds, in: bounds)
                            }
                        }
                        ForEach(validPresets, id: \.self) { scale in
                            Button {
                                viewport.zoom(to: scale, anchoredAt: center)
                            } label: {
                                Text(Double(scale), format: .percent)
                            }
                        }
                    } label: {
                        level
                    }
                    .accessibilityLabel(Text("Zoom Level", bundle: .module))
                    .accessibilityValue(level)
                } else {
                    level
                }

                Button(LocalizedStringResource("Zoom In", bundle: .module), systemImage: "plus.magnifyingglass") {
                    viewport.zoom(by: stepFactor, anchoredAt: center)
                }
                .labelStyle(.iconOnly)
                .disabled(viewport.scale >= viewport.scaleRange.upperBound)

                if viewport.rotation != .zero {
                    Button(LocalizedStringResource("Reset Rotation", bundle: .module), systemImage: "arrow.counterclockwise") {
                        viewport.rotate(to: .zero, anchoredAt: center)
                    }
                    .labelStyle(.iconOnly)
                }
            }
            .surface(.control(), in: Capsule())
        }
    }

    private var level: Text {
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return Text(Double(viewport.scale), format: format).monospacedDigit()
    }
}
