import AppKit
public import CoreGraphics
import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum CanvasCoordinateSpace: Hashable {
    case viewport

    static var named: NamedCoordinateSpace { .named(Self.viewport) }
}

// --- [MODELS] --------------------------------------------------------------------------

public nonisolated struct CanvasViewport: Equatable, Sendable {
    // --- [TRANSFORM]

    public private(set) var offset: CGPoint
    public private(set) var scale: CGFloat
    public let scaleRange: ClosedRange<CGFloat>
    @usableFromInline static let defaultScaleRange: ClosedRange<CGFloat> = 0.05...4

    public init() {
        offset = .zero
        scale = 1
        scaleRange = Self.defaultScaleRange
    }

    public init?(offset: CGPoint = .zero, scale: CGFloat = 1, scaleRange: ClosedRange<CGFloat> = Self.defaultScaleRange) {
        guard scale.isFinite, scaleRange.lowerBound > 0,
            (1 / scaleRange.lowerBound).isFinite, scaleRange.upperBound.isFinite
        else { return nil }
        let clamped = min(scaleRange.upperBound, max(scale, scaleRange.lowerBound))
        guard (offset.x / clamped).isFinite, (offset.y / clamped).isFinite else { return nil }
        self.offset = offset
        self.scale = clamped
        self.scaleRange = scaleRange
    }

    public var worldToViewport: CGAffineTransform {
        CGAffineTransform(translationX: offset.x, y: offset.y).scaledBy(x: scale, y: scale)
    }

    public var viewportToWorld: CGAffineTransform {
        CGAffineTransform(a: 1 / scale, b: 0, c: 0, d: 1 / scale, tx: -offset.x / scale, ty: -offset.y / scale)
    }

    // --- [NAVIGATION]

    public mutating func pan(by translation: CGSize) {
        let x = offset.x + translation.width
        let y = offset.y + translation.height
        guard x.isFinite, y.isFinite, (x / scale).isFinite, (y / scale).isFinite else { return }
        offset = CGPoint(x: x, y: y)
    }

    public mutating func zoom(by multiplier: CGFloat, anchoredAt anchor: CGPoint) {
        guard multiplier > 0 else { return }
        zoom(to: scale * multiplier, anchoredAt: anchor)
    }

    public mutating func zoom(to requestedScale: CGFloat, anchoredAt anchor: CGPoint) {
        guard !requestedScale.isNaN else { return }
        let target = min(scaleRange.upperBound, max(requestedScale, scaleRange.lowerBound))
        guard target != scale, anchor.x.isFinite, anchor.y.isFinite else { return }
        let worldPoint = anchor.applying(viewportToWorld)
        place(worldPoint, at: anchor, scale: target)
    }

    public mutating func fit(_ content: CGRect, in bounds: CGRect, margin: CGFloat = 0, maximumScale: CGFloat = 1) {
        let inset = max(0, margin)
        let available = bounds.insetBy(dx: inset, dy: inset)
        guard !available.isEmpty, !available.isInfinite, !content.isEmpty, !content.isInfinite, maximumScale > 0
        else { return }
        let fitted = min(available.width / content.width, available.height / content.height, maximumScale)
        let target = min(scaleRange.upperBound, max(fitted, scaleRange.lowerBound))
        place(CGPoint(x: content.midX, y: content.midY), at: CGPoint(x: bounds.midX, y: bounds.midY), scale: target)
    }

    public func isVisible(_ content: CGRect, in bounds: CGRect, margin: CGFloat = 0) -> Bool {
        bounds.insetBy(dx: -margin, dy: -margin).intersects(content.applying(worldToViewport))
    }

    private mutating func place(_ worldPoint: CGPoint, at anchor: CGPoint, scale target: CGFloat) {
        let x = anchor.x.addingProduct(-worldPoint.x, target)
        let y = anchor.y.addingProduct(-worldPoint.y, target)
        guard x.isFinite, y.isFinite, (x / target).isFinite, (y / target).isFinite else { return }
        scale = target
        offset = CGPoint(x: x, y: y)
    }
}

private nonisolated enum CanvasWheelSequence {
    // --- [STATE]

    enum Mode {
        case pan
        case zoom
    }

    case idle
    case direct(Mode)
    case released(Mode)

    // --- [ROUTING]

    mutating func route(
        _ directPhase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        modifiers: NSEvent.ModifierFlags,
    ) -> Mode? {
        let isMomentum = !momentumPhase.isEmpty
        let phase = isMomentum ? momentumPhase : directPhase
        let ends = !phase.isDisjoint(with: [.ended, .cancelled])
        let intent: Mode = modifiers.isDisjoint(with: [.command, .control]) ? .pan : .zoom
        switch (isMomentum, self) {
            case (false, _) where phase.isEmpty:
                return intent
            case (_, _) where phase.contains(.mayBegin), (true, _) where ends:
                self = .idle
            case (false, .direct(let mode)) where ends:
                self = .released(mode)
            case (_, _) where ends || phase.isDisjoint(with: [.began, .changed]):
                break
            case (true, .direct(let mode)), (true, .released(let mode)):
                self = .released(mode)
                return mode == .pan ? .pan : nil
            case (true, .idle):
                return .pan
            case (false, .direct(let mode)) where !phase.contains(.began):
                return mode
            case (false, _):
                self = .direct(intent)
                return intent
        }
        return nil
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct InfiniteCanvas<Content: View, Background: View>: View {
    @Binding private var viewport: CanvasViewport
    @GestureState private var isNavigating = false
    @State private var navigation: (origin: CanvasViewport, preview: CanvasViewport?)?
    @Environment(\.isEnabled) private var isEnabled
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
        let displayed = navigable && isNavigating ? activePreview ?? viewport : viewport
        CanvasPlacementLayout(viewport: displayed) { content }
            .environment(\.canvasPlacementViewport, displayed)
            .background {
                Color.clear
                    .overlay { background(displayed) }
                    .contentShape(.interaction, Rectangle())
                    .gesture(navigationGesture, isEnabled: navigable)
            }
            .background {
                if navigable, !isNavigating { CanvasScrollSurface(viewport: $viewport) }
            }
            .coordinateSpace(CanvasCoordinateSpace.named)
            .layoutDirectionBehavior(.fixed)
            .contentShape(Rectangle())
            .clipped()
            .onChange(of: isNavigating) { if !isNavigating { navigation = nil } }
            .onChange(of: navigable) { if !navigable { navigation?.preview = nil } }
            .onChange(of: viewport) { if navigation?.origin != viewport { navigation?.preview = nil } }
    }

    private var activePreview: CanvasViewport? {
        navigation?.origin == viewport ? navigation?.preview : nil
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
                navigation = (origin, navigated(by: value, from: origin))
            }
            .onEnded { value in
                defer { navigation = nil }
                guard isNavigationEnabled, isEnabled, activePreview != nil, let navigation else { return }
                viewport = navigated(by: value, from: navigation.origin)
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
}

private struct CanvasScrollSurface: NSViewRepresentable {
    @Binding var viewport: CanvasViewport

    func makeNSView(context _: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateNSView(_ view: Surface, context _: Context) {
        view.onScroll = { [weak view] event in
            guard let view, let window = unsafe view.window, event.window === window else { return false }
            guard
                let mode = view.wheelSequence.route(
                    event.phase,
                    momentumPhase: event.momentumPhase,
                    modifiers: event.modifierFlags,
                )
            else { return true }
            let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
            let vertical = event.scrollingDeltaY * unit
            let current = viewport
            var next = current
            switch mode {
                case .pan:
                    next.pan(by: CGSize(width: event.scrollingDeltaX * unit, height: vertical))
                case .zoom:
                    let anchor = view.convert(event.locationInWindow, from: nil)
                    let deviceDelta = event.isDirectionInvertedFromDevice ? -vertical : vertical
                    next.zoom(by: exp(deviceDelta / 100), anchoredAt: anchor)
            }
            if next != current { viewport = next }
            return true
        }
    }

    static func dismantleNSView(_ view: Surface, coordinator _: ()) {
        view.onScroll = nil
    }

    final class Surface: WheelReceiver {
        fileprivate var wheelSequence = CanvasWheelSequence.idle

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard NSApp.currentEvent?.type == .scrollWheel else { return nil }
            return super.hitTest(point)
        }
    }
}

public struct CanvasDotGrid: View {
    private static let dotBudget: CGFloat = 16_384
    private let viewport: CanvasViewport
    private let spacing: CGFloat
    private let minimumSpacing: CGFloat
    private let diameter: CGFloat
    private let color: Color

    public init(
        viewport: CanvasViewport,
        spacing: CGFloat = 24,
        minimumSpacing: CGFloat = 12,
        diameter: CGFloat = 2,
        color: Color = .secondary.opacity(0.45),
    ) {
        self.viewport = viewport
        self.spacing = spacing
        self.minimumSpacing = minimumSpacing
        self.diameter = diameter
        self.color = color
    }

    public var body: some View {
        Canvas { context, size in
            let base = spacing * viewport.scale
            guard base > 0, base.isFinite, minimumSpacing.isFinite, minimumSpacing >= 1, diameter > 0,
                size.width.isFinite, size.width > 0, size.height.isFinite, size.height > 0
            else { return }
            let exponent = minimumSpacing.exponent + (minimumSpacing.significand > base.significand ? 1 : 0)
            var step = CGFloat(sign: .plus, exponent: max(base.exponent, exponent), significand: base.significand)
            let radius = min(diameter, step) / 2
            while step.isFinite, size.width / step + 2 > Self.dotBudget / (size.height / step + 2) {
                step *= 2
            }
            guard step.isFinite else { return }
            let centers: (CGFloat, CGFloat) -> StrideThrough<CGFloat> = { origin, length in
                let phase = origin.remainder(dividingBy: step)
                let first = phase < -radius ? phase + step : phase
                return stride(from: first, through: min(length + radius, .greatestFiniteMagnitude), by: step)
            }
            let columns = centers(viewport.offset.x, size.width)
            let dots = Path { path in
                for row in centers(viewport.offset.y, size.height) {
                    for column in columns {
                        path.addEllipse(in: CGRect(x: column - radius, y: row - radius, width: radius * 2, height: radius * 2))
                    }
                }
            }
            context.fill(dots, with: .color(color))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

public struct CanvasZoomControls: View {
    @Binding private var viewport: CanvasViewport
    private let bounds: CGRect
    private let contentBounds: CGRect?

    public init(viewport: Binding<CanvasViewport>, bounds: CGRect, contentBounds: CGRect? = nil) {
        _viewport = viewport
        self.bounds = bounds
        self.contentBounds = contentBounds
    }

    public var body: some View {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let presets = [0.5, 1].filter(viewport.scaleRange.contains)
        ControlGroup {
            Button(
                .zoomOut,
                systemImage: "minus.magnifyingglass",
            ) {
                viewport.zoom(by: 0.8, anchoredAt: center)
            }
            .labelStyle(.iconOnly)
            .disabled(viewport.scale <= viewport.scaleRange.lowerBound)

            if contentBounds != nil || !presets.isEmpty {
                Menu {
                    if let contentBounds {
                        Button(
                            .zoomToFit,
                            systemImage: "arrow.up.left.and.arrow.down.right",
                        ) {
                            viewport.fit(contentBounds, in: bounds)
                        }
                    }
                    ForEach(presets, id: \.self) { scale in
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

            Button(
                .zoomIn,
                systemImage: "plus.magnifyingglass",
            ) {
                viewport.zoom(by: 1.25, anchoredAt: center)
            }
            .labelStyle(.iconOnly)
            .disabled(viewport.scale >= viewport.scaleRange.upperBound)
        }
    }

    private var level: Text {
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return Text(Double(viewport.scale), format: format).monospacedDigit()
    }
}
