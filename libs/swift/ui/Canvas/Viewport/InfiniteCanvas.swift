public import Interface
internal import AppKit
public import CoreGraphics
internal import Desktop
public import Effects
internal import Foundation
internal import Encoding
internal import Pointer
public import SwiftUI
internal import Algorithms

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasViewportPresentation: Sendable {
    case live
    case presented(CanvasViewport?)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CanvasNavigation: OptionSet, Sendable {
    public static let pan = Self(rawValue: 1 << 0)
    public static let magnify = Self(rawValue: 1 << 1)
    public static let rotate = Self(rawValue: 1 << 2)
    public static let wheel = Self(rawValue: 1 << 3)
    public static let keyboard = Self(rawValue: 1 << 4)
    public static let standard: Self = [.pan, .magnify, .rotate, .wheel]
    public static let all: Self = [.standard, .keyboard]

    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }
}

public struct CanvasGridPolicy: Equatable, Sendable {
    public let pattern: FieldEffect.GridPattern
    public let spacing: CGFloat
    public let minimumSpacing: CGFloat
    public let diameter: CGFloat
    public let strokeWidth: CGFloat
    public let color: Color?
    public let opacity: CGFloat

    public init(
        pattern: FieldEffect.GridPattern = .dots, spacing: CGFloat = 24, minimumSpacing: CGFloat = 12, diameter: CGFloat = 2, strokeWidth: CGFloat = 1, color: Color? = nil, opacity: CGFloat = 0.45
    ) {
        self.pattern = pattern
        self.spacing = spacing.isFinite ? max(4, spacing) : 24
        self.minimumSpacing = minimumSpacing.isFinite ? max(4, minimumSpacing) : 12
        self.diameter = diameter.isFinite ? max(0, diameter) : 2
        self.strokeWidth = strokeWidth.isFinite ? max(0, strokeWidth) : 1
        self.color = color
        self.opacity = opacity.isFinite ? min(max(0, opacity), 1) : 0.45
    }
}

private struct CanvasDrag {
    let source: CanvasGesture.Source
    let origin: CanvasViewport
    let base: CanvasViewport
    let preview: CanvasViewport
    let anchor: CGPoint?
}

private struct CanvasInertia {
    private struct Edge {
        let boundary: CGFloat
        let arrival: TimeInterval
        let settle: ResidualScrollCurve?

        var end: TimeInterval { arrival + (settle?.restDuration ?? 0) }

        init?(start: CGFloat, velocity: CGFloat, limits: ClosedRange<CGFloat>?, dimension: CGFloat, axis: Axis, coast: CanvasCoast, rubberBand: RubberBand?, epsilon: CGFloat) {
            switch limits {
            case let limits?:
                let nearest = min(limits.upperBound, max(limits.lowerBound, start))
                let residual = start - nearest
                switch (residual, rubberBand) {
                case (0, _):
                    let destination = velocity > 0 ? limits.upperBound : limits.lowerBound
                    switch coast.arrival(at: destination - start, along: axis) {
                    case let contact?:
                        boundary = destination
                        arrival = contact.time
                        settle = rubberBand.map { _ in ResidualScrollCurve(delta: 0, restEpsilon: epsilon, initialVelocity: contact.velocity) }
                    case nil: return nil
                    }
                case (_, let band?):
                    let overscroll = band.inverseOffset(for: residual, dimension: dimension)
                    boundary = nearest
                    arrival = 0
                    settle = ResidualScrollCurve(delta: residual, restEpsilon: epsilon, initialVelocity: band.derivative(at: overscroll, dimension: dimension) * velocity)
                case (_, nil):
                    boundary = nearest
                    arrival = 0
                    settle = nil
                }
            case nil: return nil
            }
        }

        func position(at elapsed: TimeInterval, coasting: CGFloat) -> CGFloat { elapsed < arrival ? coasting : boundary + (settle?.residual(at: elapsed - arrival) ?? 0) }
    }

    private let origin: CanvasViewport
    let startedAt: TimeInterval
    var applied: CanvasViewport
    private let coast: CanvasCoast
    private let horizontal: Edge?
    private let vertical: Edge?
    let duration: TimeInterval

    init?(from viewport: CanvasViewport, at time: TimeInterval, velocity: CGVector, contentBounds: CGRect?, rubberBand: RubberBand?) {
        let speed = velocity.finiteOrZero
        let coast = CanvasCoast(initialVelocity: speed)
        let limits = viewport.offsetLimits(for: contentBounds)
        let epsilon = 0.5 / viewport.backingScale
        let horizontal = Edge(
            start: viewport.offset.x, velocity: speed.dx, limits: limits?.x, dimension: viewport.viewportSize.width, axis: .horizontal, coast: coast, rubberBand: rubberBand, epsilon: epsilon)
        let vertical = Edge(
            start: viewport.offset.y, velocity: speed.dy, limits: limits?.y, dimension: viewport.viewportSize.height, axis: .vertical, coast: coast, rubberBand: rubberBand, epsilon: epsilon)
        let duration = max(horizontal?.end ?? (speed.dx == 0 ? 0 : coast.duration), vertical?.end ?? (speed.dy == 0 ? 0 : coast.duration))
        switch duration {
        case 0... where duration.isFinite && duration > 0:
            origin = viewport
            startedAt = time
            applied = viewport
            self.coast = coast
            self.horizontal = horizontal
            self.vertical = vertical
            self.duration = duration
        default: return nil
        }
    }

    func viewport(at elapsed: TimeInterval) -> CanvasViewport {
        let delta = coast.displacement(at: elapsed)
        let x = horizontal?.position(at: elapsed, coasting: origin.offset.x + delta.width)
        let y = vertical?.position(at: elapsed, coasting: origin.offset.y + delta.height)
        return origin.translated(by: CGSize(width: x.map { $0 - origin.offset.x } ?? delta.width, height: y.map { $0 - origin.offset.y } ?? delta.height))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var canvasFit = CanvasFit() }

public struct InfiniteCanvas<Content: View, Background: View>: View {
    @Binding private var viewport: CanvasViewport
    @GestureState private var touchOwner: CanvasGesture.Source?
    @GestureState private var transformOwner: CanvasGesture.Source?
    @FocusState private var focused: Bool
    @State private var drag: CanvasDrag?
    @State private var interruptedSources: Set<CanvasGesture.Source> = []
    @State private var inertia: CanvasInertia?
    @State private var wheel: (mode: CanvasWheelMode, policy: CanvasWheelPolicy)?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.motionPolicy) private var motionPolicy

    private let contentBounds: CGRect?
    private let presentation: CanvasViewportPresentation
    private let fit: CanvasFit
    private let rubberBand: RubberBand?
    private let isNavigationEnabled: Bool
    private let navigation: CanvasNavigation
    private let wheelPolicy: CanvasWheelPolicy
    private let onSelection: ((CGPoint) -> Void)?
    private let onNavigation: (() -> Void)?
    private let background: (CanvasViewport) -> Background
    private let content: (CanvasViewport) -> Content

    public init(
        viewport: Binding<CanvasViewport>, presentation: CanvasViewportPresentation = .live, contentBounds: CGRect? = nil, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil,
        isNavigationEnabled: Bool = true, navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy = .init(), onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder background: @escaping (CanvasViewport) -> Background, @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        _viewport = viewport
        self.presentation = presentation
        self.contentBounds = contentBounds
        self.fit = fit
        self.rubberBand = rubberBand
        self.isNavigationEnabled = isNavigationEnabled
        self.navigation = navigation
        self.wheelPolicy = wheelPolicy
        self.onSelection = onSelection
        self.onNavigation = onNavigation
        self.background = background
        self.content = content
    }

    private var navigable: Bool { isNavigationEnabled && isEnabled }

    private var canNavigateWithKeyboard: Bool { navigable && navigation.contains(.keyboard) }

    private var allowsInertia: Bool { navigable && navigation.contains(.pan) && motionPolicy == .system && !renderActivity.isPaused }

    private var activeViewport: CanvasViewport { navigable && drag?.origin == viewport ? drag?.preview ?? viewport : viewport }

    private var contentViewport: CanvasViewport? {
        switch presentation {
        case .live: activeViewport
        case .presented(let viewport): viewport
        }
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: inertia == nil || !allowsInertia)) { timeline in
            let displayed = contentViewport
            let requested = activeViewport
            CanvasPlacementLayout(viewport: displayed ?? requested) { displayed.map(content) }.environment(\.canvasPlacementViewport, displayed).environment(\.canvasFit, fit).background {
                Color.clear.overlay { background(requested) }.contentShape(.interaction, Rectangle()).pointerDrag(
                    .init(minimumDistance: 10), coordinateSpace: .canvasViewport, isEnabled: navigable && navigation.contains(.pan), onTransition: receivePointerDrag
                ).gesture(touchPanGesture, isEnabled: navigable && navigation.contains(.pan)).simultaneousGesture(selectionGesture, isEnabled: navigable && onSelection != nil)
            }.simultaneousGesture(transformGesture, isEnabled: navigable && !navigation.isDisjoint(with: [.magnify, .rotate])).onChange(of: timeline.date) { _, date in
                advanceInertia(at: date.timeIntervalSinceReferenceDate)
            }
        }.coordinateSpace(.canvasViewport).layoutDirectionBehavior(.fixed).contentShape(Rectangle()).clipped().onRoutedWheel(handleScroll).focusable(canNavigateWithKeyboard, interactions: .edit)
            .focused($focused).onKeyPress { handleKey($0) }.onGeometryChange(for: CGSize.self, of: \.size) { size in resize(to: size, backingScale: displayScale) }.onChange(of: displayScale) {
                _, scale in resize(to: viewport.viewportSize, backingScale: scale)
            }.onChange(of: contentBounds) { resize(to: viewport.viewportSize, backingScale: displayScale) }.onChange(of: fit) { resize(to: viewport.viewportSize, backingScale: displayScale) }
            .onChange(of: touchOwner, endReleasedGesture).onChange(of: transformOwner, endReleasedGesture).onChange(of: allowsInertia) { _, allowed in
                switch inertia {
                case .some where !allowed: cancelInertia()
                default: break
                }
            }.onChange(of: navigable ? navigation : []) { cancelNavigation() }.onWindowEvent { event, state in
                switch event {
                case .willResignActive, .resignedKey, .willClose, .willMiniaturize, .willBeginSheet: cancelNavigation()
                case .changedOcclusion where state.isOccluded: cancelNavigation()
                default: break
                }
            }.onDisappear(perform: cancelNavigation)
    }

    private func resize(to size: CGSize, backingScale: CGFloat) {
        viewport = viewport.resized(to: size, backingScale: backingScale, contentBounds: contentBounds, fit: fit).constrained(to: contentBounds)
    }

    // --- [NAVIGATION]

    private var touchPanGesture: some Gesture {
        gesture(DragGesture(coordinateSpace: .canvasViewport, inputKinds: .directTouch), ownership: $touchOwner, source: .touch) { value in
            .pan(.touch, value.translation, CGVector(dx: value.velocity.width, dy: value.velocity.height), value.time.timeIntervalSinceReferenceDate)
        }
    }

    private var transformGesture: some Gesture {
        let input: AnyGesture<CanvasGesture> =
            switch (navigation.contains(.magnify), navigation.contains(.rotate)) {
            case (true, false): AnyGesture(MagnifyGesture().map { .transform($0.magnification, .zero, $0.startLocation) })
            case (false, _): AnyGesture(RotateGesture().map { .transform(1, $0.rotation, $0.startLocation) })
            case (true, true):
                AnyGesture(
                    MagnifyGesture().simultaneously(with: RotateGesture()).map { value in
                        .transform(value.first?.magnification ?? 1, value.second?.rotation ?? .zero, value.first?.startLocation ?? value.second?.startLocation)
                    })
            }
        return gesture(input, ownership: $transformOwner, source: .transform) { $0 }
    }

    private var selectionGesture: some Gesture {
        SpatialTapGesture(coordinateSpace: .canvasViewport, inputKinds: [.pointer, .directTouch]).onEnded { value in
            switch contentViewport.flatMap({ FinitePoint(value.location.applying($0.viewportToWorld)) }) {
            case let point?:
                focused = canNavigateWithKeyboard
                onSelection?(point.cgPoint)
            case nil: break
            }
        }
    }

    private func gesture<Value: Gesture>(
        _ gesture: Value, ownership: GestureState<CanvasGesture.Source?>, source: CanvasGesture.Source, project: @escaping (Value.Value) -> CanvasGesture
    ) -> some Gesture where Value.Value: Equatable {
        gesture.updating(ownership) { _, owner, transaction in
            transaction.disablesAnimations = true
            owner = source
        }.onChanged { value in update(project(value)) }.onEnded { value in finish(project(value)) }
    }

    private func receivePointerDrag(_ transition: Drag.Transition) {
        let input = transition.sample.map { sample in CanvasGesture.pan(.pointer, sample.translation, sample.velocity, Date.timeIntervalSinceReferenceDate) }
        switch (transition.phase, input) {
        case (.pending, _): endGesture(from: .pointer)
        case (.active, let input?): update(input)
        case (.ended, let input?):
            finish(input)
            endGesture(from: .pointer)
        case (.cancelled, _): endGesture(from: .pointer)
        default: break
        }
    }

    private func update(_ input: CanvasGesture) {
        switch (navigable && !interruptedSources.contains(input.source), drag) {
        case (true, let current?) where current.source == input.source && current.origin == viewport: drag = tracking(input, from: current)
        case (true, _) where drag == nil || input.source == .transform && drag?.source != .transform:
            drag.map { _ = interruptedSources.insert($0.source) }
            let base = viewport.removingRubberBand(rubberBand, within: contentBounds)
            inertia = nil
            wheel = nil
            focused = canNavigateWithKeyboard
            onNavigation?()
            drag = tracking(input, from: CanvasDrag(source: input.source, origin: viewport, base: base, preview: viewport, anchor: input.anchor))
        default: break
        }
    }

    private func finish(_ input: CanvasGesture) {
        switch drag {
        case let current? where current.source == input.source:
            drag = nil
            switch viewport {
            case current.origin where navigable:
                switch input {
                case .pan(_, _, let velocity, let time) where allowsInertia:
                    let settled = CanvasInertia(from: current.preview, at: time, velocity: velocity, contentBounds: contentBounds, rubberBand: rubberBand)
                    inertia = settled
                    viewport = settled?.applied ?? current.preview.constrained(to: contentBounds)
                case .pan, .transform: viewport = input.projected(from: current.base, anchor: current.anchor ?? input.anchor).constrained(to: contentBounds)
                }
            default: break
            }
        default: break
        }
    }

    private func cancelNavigation() {
        switch drag {
        case let active?:
            _ = interruptedSources.insert(active.source)
            constrainViewport(replacing: active.origin)
        case nil: break
        }
        drag = nil
        cancelInertia()
        wheel = nil
    }

    private func cancelInertia() {
        switch inertia.take() {
        case let active?: constrainViewport(replacing: active.applied)
        default: break
        }
    }

    private func constrainViewport(replacing previous: CanvasViewport) {
        let constrained = previous.constrained(to: contentBounds)
        switch viewport {
        case previous where constrained != previous: viewport = constrained
        default: break
        }
    }

    private func endGesture(from source: CanvasGesture.Source) {
        interruptedSources.remove(source)
        switch drag {
        case let active? where active.source == source:
            drag = nil
            constrainViewport(replacing: active.origin)
        default: break
        }
    }

    private func endReleasedGesture(_ previous: CanvasGesture.Source?, _ current: CanvasGesture.Source?) {
        switch (previous, current) {
        case (let owner?, nil): endGesture(from: owner)
        default: break
        }
    }

    private func handleKey(_ key: KeyPress) -> KeyPress.Result {
        switch (canNavigateWithKeyboard, key.key) {
        case (true, .escape) where drag != nil || wheel != nil || inertia != nil:
            cancelNavigation()
            return .handled
        case (true, _) where navigation.contains(.pan) && drag == nil && key.modifiers.isSubset(of: .numericPad):
            let line = wheelPolicy.panPointsPerLine
            let translation: CGSize =
                switch key.key {
                case .leftArrow: CGSize(width: line.width, height: 0)
                case .rightArrow: CGSize(width: -line.width, height: 0)
                case .upArrow: CGSize(width: 0, height: line.height)
                case .downArrow: CGSize(width: 0, height: -line.height)
                default: .zero
                }
            switch viewport.translated(by: translation).constrained(to: contentBounds) {
            case let target where target != viewport:
                cancelNavigation()
                onNavigation?()
                viewport = target
                return .handled
            default: return .ignored
            }
        default: return .ignored
        }
    }

    private func tracking(_ input: CanvasGesture, from current: CanvasDrag) -> CanvasDrag {
        let anchor = current.anchor ?? input.anchor
        let preview = input.projected(from: current.base, anchor: anchor).constrained(to: contentBounds, rubberBand: rubberBand)
        return CanvasDrag(source: current.source, origin: current.origin, base: current.base, preview: preview, anchor: anchor)
    }

    private func advanceInertia(at timestamp: TimeInterval) {
        switch inertia {
        case var active? where allowsInertia && active.applied == viewport:
            let elapsed = max(0, timestamp - active.startedAt)
            active.applied = active.viewport(at: elapsed)
            inertia = elapsed >= active.duration ? nil : active
            viewport = active.applied
        default: cancelInertia()
        }
    }

    private func handleScroll(_ delivery: WheelDelivery) -> Bool {
        switch delivery {
        case .interrupted:
            wheel = nil
            return false
        case .packet(let sample, _, let anchor, let onset?) where navigable && drag == nil && navigation.contains(.wheel):
            let mode = CanvasWheelMode(onset, at: anchor, policy: wheelPolicy)
            let proposed = mode.applying(sample, to: viewport, policy: wheelPolicy).constrained(to: contentBounds)
            let accepted: CanvasWheelMode? =
                switch mode {
                case .pan where navigation.contains(.pan) && proposed != viewport: mode
                case .zoom where navigation.contains(.magnify) && sample.hasMotion && sample.delta.dy != 0: mode
                default: nil
                }
            switch accepted {
            case let ownership?:
                switch sample.timing.stage {
                case .impulse: break
                default: wheel = (ownership, wheelPolicy)
                }
                inertia = nil
                focused = canNavigateWithKeyboard
                onNavigation?()
                viewport = proposed
                return true
            case nil: return false
            }
        case .packet(let sample, _, _, nil):
            switch wheel {
            case let active? where navigable:
                let proposed = active.mode.applying(sample, to: viewport, policy: active.policy).constrained(to: contentBounds)
                switch (sample.timing.stage, active.mode) {
                case (.cancel, _), (.momentumEnd, _), (.momentumCancel, _), (.release, .zoom): wheel = nil
                default: break
                }
                switch proposed {
                case viewport: break
                default: viewport = proposed
                }
                return true
            case .some:
                wheel = nil
                return false
            case nil: return false
            }
        case .packet: return false
        }
    }
}

extension InfiniteCanvas where Background == CanvasDotGrid {
    public init(
        viewport: Binding<CanvasViewport>, contentBounds: CGRect? = nil, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true,
        navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy = .init(), grid: CanvasGridPolicy = .init(), onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        self.init(
            viewport: viewport, contentBounds: contentBounds, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation, wheelPolicy: wheelPolicy,
            onNavigation: onNavigation, onSelection: onSelection, background: { CanvasDotGrid(viewport: $0, policy: grid) }, content: content)
    }
}

private enum CanvasGesture: Equatable {
    case pan(Source, CGSize, CGVector, TimeInterval)
    case transform(CGFloat, Angle, CGPoint?)

    enum Source: Hashable { case pointer, touch, transform }

    var source: Source {
        switch self {
        case .pan(let source, _, _, _): source
        case .transform: .transform
        }
    }

    var anchor: CGPoint? {
        switch self {
        case .pan: nil
        case .transform(_, _, let anchor): anchor
        }
    }

    func projected(from origin: CanvasViewport, anchor: CGPoint?) -> CanvasViewport {
        switch self {
        case .pan(_, let translation, _, _): origin.translated(by: translation)
        case .transform(let scale, let rotation, _): origin.transformed(by: scale, rotation: rotation, anchoredAt: anchor ?? origin.center)
        }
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
        let pixels = viewport.showsPixelGrid
        let step = pixels ? max(4, viewport.scale) : resolvedStep
        let pattern: FieldEffect.GridPattern = pixels ? .grid : policy.pattern
        let radius = min(policy.diameter, step) / 2
        let color = policy.color ?? theme.colors.border.color(for: colorScheme, contrast: contrast).swiftUIColor

        GeometryReader { proxy in
            let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
            let inverseRotation = CGAffineTransform(rotationAngle: -viewport.rotation.radians)
            let unrotated = CGRect(origin: .zero, size: proxy.size).applying(inverseRotation).size
            let period = pattern == .checker ? step * 2 : step
            let original = viewport.offset
            let anchor = CGPoint(x: original.x - center.x, y: original.y - center.y).applying(inverseRotation)
            let phaseX = (anchor.x + unrotated.width / 2 - step / 2).truncatingRemainder(dividingBy: period)
            let phaseY = (anchor.y + unrotated.height / 2 - step / 2).truncatingRemainder(dividingBy: period)
            Color.clear.frame(width: unrotated.width + 2 * period, height: unrotated.height + 2 * period).surfaceEffect(
                FieldEffect.patternGrid(pattern: pattern, spacing: step, strokeWidth: policy.strokeWidth, dotRadius: radius, color: color, opacity: policy.opacity)
            ).offset(x: phaseX, y: phaseY).rotationEffect(viewport.rotation).position(center)
        }.clipped().allowsHitTesting(false).accessibilityHidden(true)
    }

    private var resolvedStep: CGFloat {
        let base = policy.spacing * viewport.scale
        switch base {
        case _ where base.isFinite && base > 0:
            let power = max(0, ceil(log2(policy.minimumSpacing) - log2(base)))
            let step = base * exp2(power)
            return step.isFinite ? step : policy.minimumSpacing
        default: return policy.minimumSpacing
        }
    }
}

public struct CanvasZoomControls: View {
    @Environment(\.theme) private var theme
    @Environment(\.canvasFit) private var inheritedFit
    @Binding private var viewport: CanvasViewport
    private let bounds: CGRect
    private let contentBounds: CGRect?
    private let fit: CanvasFit?
    private let presets: [CGFloat]
    private let stepFactor: CGFloat

    public init(viewport: Binding<CanvasViewport>, bounds: CGRect, contentBounds: CGRect? = nil, fit: CanvasFit? = nil, presets: [CGFloat] = [0.5, 1.0, 2.0], stepFactor: CGFloat = 1.25) {
        _viewport = viewport
        self.bounds = bounds
        self.contentBounds = contentBounds
        self.fit = fit
        self.presets = presets
        self.stepFactor = stepFactor.isFinite && stepFactor > 1 ? stepFactor : 1.25
    }

    public var body: some View {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let validPresets = presets.filter(viewport.scaleRange.contains)
        GlassEffectContainer(spacing: theme.spacing.sm) {
            ControlGroup {
                button(.zoomOut).labelStyle(.iconOnly)

                switch (contentBounds, validPresets) {
                case (nil, []): level
                default:
                    Menu {
                        switch contentBounds {
                        case .some: button(.fit)
                        case nil: EmptyView()
                        }
                        ForEach(Array(validPresets.uniqued()), id: \.self) { scale in
                            Button {
                                viewport.zoom(to: scale, anchoredAt: center)
                            } label: {
                                Text(Double(scale), format: .percent)
                            }
                        }
                    } label: {
                        level
                    }.accessibilityLabel(Text("Zoom Level", bundle: .module)).accessibilityValue(level)
                }

                button(.zoomIn).labelStyle(.iconOnly)

                switch viewport.rotation {
                case .zero: EmptyView()
                default: button(.resetRotation).labelStyle(.iconOnly)
                }
            }.surface(.control(), in: Capsule())
        }
    }

    private func button(_ action: CanvasZoomAction) -> some View {
        let controls = action.controls
        let target = action.applying(to: viewport, in: bounds, content: contentBounds, fit: fit ?? inheritedFit, step: stepFactor)
        return Button(controls.title, systemImage: controls.symbol) { viewport = target }.disabled(target == viewport)
    }

    private var level: Text {
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return Text(Double(viewport.scale), format: format).monospacedDigit()
    }
}
