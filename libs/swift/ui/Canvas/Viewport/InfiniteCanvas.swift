internal import Algorithms
public import CoreGraphics
internal import Desktop
internal import Effects
internal import Foundation
public import Interface
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum CanvasViewportPresentation: Sendable {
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

extension EnvironmentValues { @Entry var canvasFit = CanvasFit() }

public struct InfiniteCanvas<Content: View, Background: View>: View {
    @Binding private var viewport: CanvasViewport
    @GestureState private var touchOwner: CanvasGesture.Source?
    @GestureState private var transformOwner: CanvasGesture.Source?
    @FocusState private var focused: Bool
    @State private var drag: CanvasDrag?
    @State private var interruptedSources: Set<CanvasGesture.Source> = []
    @State private var inertia: CanvasInertia?
    @State private var wheel: (mode: CanvasWheelMode, policy: CanvasWheelPolicy)?
    @Environment(\.canvasStyle) private var canvasStyle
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
    private let requestedWheelPolicy: CanvasWheelPolicy?
    private let shortcuts: CanvasZoomShortcuts
    private let onSelection: ((CGPoint) -> Void)?
    private let onNavigation: (() -> Void)?
    private let background: (CanvasViewport) -> Background
    private let content: (CanvasViewport) -> Content

    public init(
        viewport: Binding<CanvasViewport>, contentBounds: CGRect? = nil, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true,
        navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(), onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder background: @escaping (CanvasViewport) -> Background, @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        self.init(
            viewport: viewport, presentation: .live, contentBounds: contentBounds, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation,
            wheelPolicy: wheelPolicy, shortcuts: shortcuts, onNavigation: onNavigation, onSelection: onSelection, background: background, content: content)
    }

    init(
        viewport: Binding<CanvasViewport>, presentation: CanvasViewportPresentation, contentBounds: CGRect? = nil, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil,
        isNavigationEnabled: Bool = true, navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(), onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder background: @escaping (CanvasViewport) -> Background, @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        _viewport = viewport
        self.presentation = presentation
        self.contentBounds = contentBounds
        self.fit = fit
        self.rubberBand = rubberBand
        self.isNavigationEnabled = isNavigationEnabled
        self.navigation = navigation
        requestedWheelPolicy = wheelPolicy
        self.shortcuts = shortcuts
        self.onSelection = onSelection
        self.onNavigation = onNavigation
        self.background = background
        self.content = content
    }

    private var wheelPolicy: CanvasWheelPolicy { requestedWheelPolicy ?? canvasStyle.wheelPolicy }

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
                    .init(minimumDistance: canvasStyle.panDragMinimumDistance), coordinateSpace: .canvasViewport, isEnabled: navigable && navigation.contains(.pan), onTransition: receivePointerDrag
                ).gesture(touchPanGesture, isEnabled: navigable && navigation.contains(.pan)).simultaneousGesture(selectionGesture, isEnabled: navigable && onSelection != nil)
            }.simultaneousGesture(transformGesture, isEnabled: navigable && !navigation.isDisjoint(with: [.magnify, .rotate])).onChange(of: timeline.date) { _, date in
                advanceInertia(at: date.timeIntervalSinceReferenceDate)
            }
        }.coordinateSpace(.canvasViewport).layoutDirectionBehavior(.fixed).contentShape(Rectangle()).clipped().onRoutedWheel(handleScroll).focusable(canNavigateWithKeyboard, interactions: .edit)
            .focused($focused).onKeyPress { handleKey($0) }.accessibilityActions {
                ForEach(canNavigateWithKeyboard ? CanvasZoomAction.allCases.filter { action in action.isAvailable(in: navigation) && target(for: action) != viewport } : [], id: \.self) { action in
                    Button(action.controls.title) { navigate(to: target(for: action)) }
                }
            }.onGeometryChange(for: CGSize.self, of: \.size) { size in resize(to: size, backingScale: displayScale) }.onChange(of: displayScale) { _, scale in
                resize(to: viewport.viewportSize, backingScale: scale)
            }.onChange(of: contentBounds) { resize(to: viewport.viewportSize, backingScale: displayScale) }.onChange(of: fit) { resize(to: viewport.viewportSize, backingScale: displayScale) }
            .onChange(of: touchOwner, endReleasedGesture).onChange(of: transformOwner, endReleasedGesture).onChange(of: allowsInertia) { _, allowed in
                switch inertia {
                case .some where !allowed: cancelInertia()
                default: break
                }
            }.onChange(of: navigable ? navigation : []) { cancelNavigation() }.observeWindow(onEvent: { event, state in
                switch event {
                case .willResignActive, .resignedKey, .willClose, .willMiniaturize, .willBeginSheet: cancelNavigation()
                case .changedOcclusion where state.isOccluded: cancelNavigation()
                default: break
                }
            }).onDisappear(perform: cancelNavigation)
    }

    private func resize(to size: CGSize, backingScale: CGFloat) { viewport = viewport.resized(to: size, backingScale: backingScale, contentBounds: contentBounds, fit: fit) }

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
            switch contentViewport.map({ value.location.applying($0.viewportToWorld) }) {
            case let point? where point.isFinite:
                focused = canNavigateWithKeyboard
                onSelection?(point)
            default: break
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
            switch drag {
            case let previous?: _ = interruptedSources.insert(previous.source)
            case nil: break
            }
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
        switch viewport == previous && constrained != previous ? constrained : nil {
        case let updated?: viewport = updated
        case nil: break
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
        switch (canNavigateWithKeyboard, key.key, shortcuts.action(for: key)) {
        case (true, .escape, _) where drag != nil || wheel != nil || inertia != nil:
            cancelNavigation()
            return .handled
        case (true, _, let action?) where action.isAvailable(in: navigation) && drag == nil: return navigate(to: target(for: action)) ? .handled : .ignored
        case (true, _, _) where navigation.contains(.pan) && drag == nil && key.modifiers.isSubset(of: .numericPad):
            let line = wheelPolicy.panPointsPerLine
            let translation: CGSize =
                switch key.key {
                case .leftArrow: CGSize(width: line.width, height: 0)
                case .rightArrow: CGSize(width: -line.width, height: 0)
                case .upArrow: CGSize(width: 0, height: line.height)
                case .downArrow: CGSize(width: 0, height: -line.height)
                default: .zero
                }
            return navigate(to: viewport.translated(by: translation).constrained(to: contentBounds)) ? .handled : .ignored
        default: return .ignored
        }
    }

    private func target(for action: CanvasZoomAction) -> CanvasViewport { action.applying(to: viewport, content: contentBounds, fit: fit, step: canvasStyle.zoomStepFactor) }

    @discardableResult private func navigate(to target: CanvasViewport) -> Bool {
        switch target {
        case _ where navigable && target != viewport:
            cancelNavigation()
            onNavigation?()
            viewport = target
            return true
        default: return false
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
                switch proposed == viewport ? nil : proposed {
                case let updated?: viewport = updated
                case nil: break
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
        navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, grid: CanvasGridPolicy? = nil, onNavigation: (() -> Void)? = nil, onSelection: ((CGPoint) -> Void)? = nil,
        @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        self.init(
            viewport: viewport, contentBounds: contentBounds, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation, wheelPolicy: wheelPolicy,
            onNavigation: onNavigation, onSelection: onSelection, background: { CanvasDotGrid(viewport: $0, policy: grid) }, content: content)
    }
}

private enum CanvasGesture: Equatable {
    case pan(Source, CGSize, CGVector, TimeInterval)
    case transform(CGFloat, Angle, CGPoint?)

    enum Source: Hashable {
        case pointer
        case touch
        case transform
    }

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
        case .transform(let scale, let rotation, _): origin.transformed(anchoredAt: anchor ?? origin.center, by: scale, rotation: rotation)
        }
    }
}

public struct CanvasDotGrid: View {
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private let viewport: CanvasViewport
    private let requestedPolicy: CanvasGridPolicy?

    public init(viewport: CanvasViewport, policy: CanvasGridPolicy? = nil) {
        self.viewport = viewport
        requestedPolicy = policy
    }

    private var policy: CanvasGridPolicy { requestedPolicy ?? canvasStyle.grid }

    public var body: some View {
        let activePolicy = policy
        let pixels = viewport.showsPixelGrid
        let step = pixels ? max(CanvasGridPolicy.minimumAllowedSpacing, viewport.scale) : resolvedStep(for: activePolicy)
        let pattern: FieldEffect.GridPattern = pixels ? .grid : activePolicy.pattern
        let radius = min(activePolicy.diameter, step) / 2
        let color = activePolicy.color ?? theme.colors.border.color(for: colorScheme, contrast: contrast).swiftUIColor

        GeometryReader { proxy in
            let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
            let inverseRotation = CGAffineTransform(rotationAngle: -viewport.rotation.radians)
            let unrotated = CGRect(origin: .zero, size: proxy.size).applying(inverseRotation).size
            let repeatSize: CGSize =
                switch pattern {
                case .grid, .dots: CGSize(width: step, height: step)
                case .checker: CGSize(width: 2 * step, height: 2 * step)
                case .brick: CGSize(width: step, height: 2 * step)
                case .hexagon: CGSize(width: 3 * step, height: sqrt(3) * step)
                case .triangle: CGSize(width: step, height: sqrt(3) * step)
                }
            let original = viewport.offset
            let anchor = CGPoint(x: original.x - center.x, y: original.y - center.y).applying(inverseRotation)
            let offset = pattern == .grid ? 0 : step / 2
            let phaseX = (anchor.x - offset).truncatingRemainder(dividingBy: repeatSize.width)
            let phaseY = (anchor.y + offset).truncatingRemainder(dividingBy: repeatSize.height)
            let width = unrotated.width + 2 * repeatSize.width
            let height = unrotated.height + 2 * repeatSize.height
            let side = min(width, height)
            Color.clear.frame(width: width, height: height).surfaceEffect(
                FieldEffect.patternGrid(
                    pattern: pattern, spacing: step / side, strokeWidth: activePolicy.strokeWidth / side, dotRadius: radius / side, color: color, opacity: activePolicy.opacity, cellColor: nil,
                    alternateColor: nil)
            ).offset(x: phaseX, y: phaseY).rotationEffect(viewport.rotation).position(center)
        }.clipped().allowsHitTesting(false).accessibilityHidden(true)
    }

    private func resolvedStep(for activePolicy: CanvasGridPolicy) -> CGFloat {
        let base = activePolicy.spacing * viewport.scale
        switch base {
        case _ where base.isFinite && base > 0:
            let power = max(0, ceil(log2(activePolicy.minimumSpacing) - log2(base)))
            let step = base * exp2(power)
            return step.isFinite ? step : activePolicy.minimumSpacing
        default: return activePolicy.minimumSpacing
        }
    }
}

public struct CanvasZoomControls: View {
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.theme) private var theme
    @Environment(\.canvasFit) private var inheritedFit
    @Binding private var viewport: CanvasViewport
    private let bounds: CGRect?
    private let contentBounds: CGRect?
    private let fit: CanvasFit?
    private let requestedPresets: [CGFloat]?
    private let requestedStepFactor: CGFloat?

    public init(viewport: Binding<CanvasViewport>, bounds: CGRect? = nil, contentBounds: CGRect? = nil, fit: CanvasFit? = nil, presets: [CGFloat]? = nil, stepFactor: CGFloat? = nil) {
        _viewport = viewport
        self.bounds = bounds
        self.contentBounds = contentBounds
        self.fit = fit
        requestedPresets = presets
        requestedStepFactor = stepFactor.flatMap { factor in factor.isFinite && factor > 1 ? factor : nil }
    }

    private var activePresets: [CGFloat] { requestedPresets ?? canvasStyle.zoomPresets }

    private var activeStepFactor: CGFloat { requestedStepFactor ?? canvasStyle.zoomStepFactor }

    public var body: some View {
        let bounds = bounds ?? viewport.bounds
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let validPresets = activePresets.filter(viewport.scaleRange.contains)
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
                                viewport = viewport.transformed(to: scale, anchoredAt: center).constrained(to: contentBounds, in: bounds)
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
        let target = action.applying(to: viewport, in: bounds, content: contentBounds, fit: fit ?? inheritedFit, step: activeStepFactor)
        return Button(controls.title, systemImage: controls.symbol) { viewport = target }.disabled(target == viewport)
    }

    private var level: Text {
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return Text(Double(viewport.scale), format: format).monospacedDigit()
    }
}
