internal import Algorithms
public import CoreGraphics
internal import Desktop
internal import Effects
internal import Foundation
public import Interface
internal import Pointer
internal import QuartzCore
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
    let worldAnchor: CGPoint?
    let recentVelocity: (vector: CGVector, timestamp: TimeInterval)?
}

private struct CanvasZoomFlight {
    let spring: LogZoomSpring
    let startedAt: TimeInterval
    let targetViewport: CanvasViewport
    var applied: CanvasViewport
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
    @State private var zoomFlight: CanvasZoomFlight?
    @State private var wheel: (mode: CanvasWheelMode, policy: CanvasWheelPolicy)?
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.theme) private var theme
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
    private let snapToGrid: Bool
    private let onSelection: ((CGPoint) -> Void)?
    private let onNavigation: (() -> Void)?
    private let background: (CanvasViewport) -> Background
    private let content: (CanvasViewport) -> Content

    public init(
        viewport: Binding<CanvasViewport>, contentBounds: CGRect? = nil, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true,
        navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(), snapToGrid: Bool = false, onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder background: @escaping (CanvasViewport) -> Background, @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        self.init(
            viewport: viewport, presentation: .live, contentBounds: contentBounds, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation,
            wheelPolicy: wheelPolicy, shortcuts: shortcuts, snapToGrid: snapToGrid, onNavigation: onNavigation, onSelection: onSelection, background: background, content: content)
    }

    init(
        viewport: Binding<CanvasViewport>, presentation: CanvasViewportPresentation, contentBounds: CGRect? = nil, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil,
        isNavigationEnabled: Bool = true, navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(), snapToGrid: Bool = false,
        onNavigation: (() -> Void)? = nil, onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder background: @escaping (CanvasViewport) -> Background,
        @ContentBuilder content: @escaping (CanvasViewport) -> Content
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
        self.snapToGrid = snapToGrid
        self.onSelection = onSelection
        self.onNavigation = onNavigation
        self.background = background
        self.content = content
    }

    private var wheelPolicy: CanvasWheelPolicy { requestedWheelPolicy ?? canvasStyle.wheelPolicy }

    private var navigable: Bool { isNavigationEnabled && isEnabled }

    private var canNavigateWithKeyboard: Bool { navigable && navigation.contains(.keyboard) }

    private var allowsInertia: Bool { navigable && navigation.contains(.pan) && motionPolicy == .system && !renderActivity.isPaused }

    private var allowsAnimatedZoom: Bool { navigable && navigation.contains(.magnify) && motionPolicy == .system && !renderActivity.isPaused }

    private var activeViewport: CanvasViewport { navigable && drag?.origin == viewport ? drag?.preview ?? viewport : viewport }

    private var contentViewport: CanvasViewport? {
        switch presentation {
        case .live: activeViewport
        case .presented(let viewport): viewport
        }
    }

    public var body: some View {
        let animating = (inertia != nil && allowsInertia) || (zoomFlight != nil && allowsAnimatedZoom)
        TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: !animating)) { timeline in
            let displayed = contentViewport
            let requested = activeViewport
            CanvasPlacementLayout(viewport: displayed ?? requested) { displayed.map(content) }.environment(\.canvasPlacementViewport, displayed).environment(\.canvasFit, fit).background {
                Color.clear.overlay { background(requested) }.contentShape(.interaction, Rectangle()).pointerDrag(
                    .init(minimumDistance: canvasStyle.panDragMinimumDistance), coordinateSpace: .canvasViewport, isEnabled: navigable && navigation.contains(.pan), onTransition: receivePointerDrag
                ).gesture(touchPanGesture, isEnabled: navigable && navigation.contains(.pan)).simultaneousGesture(selectionGesture, isEnabled: navigable && onSelection != nil)
            }.simultaneousGesture(transformGesture, isEnabled: navigable && !navigation.isDisjoint(with: [.magnify, .rotate])).onChange(of: timeline.date) { _, _ in
                let now = CACurrentMediaTime()
                advanceInertia(at: now)
                advanceZoomFlight(at: now)
            }
        }.coordinateSpace(.canvasViewport).layoutDirectionBehavior(.fixed).contentShape(Rectangle()).clipped().onRoutedWheel(handleScroll).focusable(canNavigateWithKeyboard, interactions: .edit)
            .focused($focused).onKeyPress { handleKey($0) }.accessibilityValue(Text(Double(viewport.scale), format: .percent)).accessibilityAdjustableAction { direction in
                switch (canNavigateWithKeyboard && navigation.contains(.magnify), direction) {
                case (true, .increment): triggerZoomAction(.zoomIn)
                case (true, .decrement): triggerZoomAction(.zoomOut)
                default: break
                }
            }.accessibilityActions {
                ForEach(canNavigateWithKeyboard ? CanvasZoomAction.allCases.filter { action in action.isAvailable(in: navigation) && target(for: action) != viewport } : [], id: \.self) { action in
                    Button(action.controls.title) { triggerZoomAction(action) }
                }
            }.onGeometryChange(for: CGSize.self, of: \.size) { size in resize(to: size, backingScale: displayScale) }.onChange(of: displayScale) { _, scale in
                resize(to: viewport.viewportSize, backingScale: scale)
            }.onChange(of: contentBounds) { resize(to: viewport.viewportSize, backingScale: displayScale) }.onChange(of: fit) { resize(to: viewport.viewportSize, backingScale: displayScale) }
            .onChange(of: touchOwner, endReleasedGesture).onChange(of: transformOwner, endReleasedGesture).onChange(of: allowsInertia) { _, allowed in
                switch inertia {
                case .some where !allowed: cancelInertia()
                default: break
                }
            }.onChange(of: allowsAnimatedZoom) { _, allowed in
                switch (allowed, zoomFlight.take()) {
                case (false, let flight?): viewport = flight.targetViewport
                case (true, let flight?): zoomFlight = flight
                case (_, nil): break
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
            .pan(.touch, value.translation, CGVector(dx: value.velocity.width, dy: value.velocity.height), CACurrentMediaTime())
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
        let input = transition.sample.map { sample in CanvasGesture.pan(.pointer, sample.translation, sample.velocity, CACurrentMediaTime()) }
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
            let starting: CanvasViewport =
                switch drag {
                case let previous?:
                    {
                        _ = interruptedSources.insert(previous.source)
                        return previous.preview
                    }()
                case nil: viewport
                }
            switch starting == viewport {
            case false: viewport = starting
            case true: ()
            }
            let base = starting.removingRubberBand(rubberBand, within: contentBounds)
            inertia = nil
            zoomFlight = nil
            wheel = nil
            focused = canNavigateWithKeyboard
            onNavigation?()
            let initialAnchor = input.anchor.flatMap { $0.isFinite ? $0 : nil }
            let initialWorldAnchor = initialAnchor.map { $0.applying(base.viewportToWorld) }.flatMap { $0.isFinite ? $0 : nil }
            let started = CanvasDrag(source: input.source, origin: starting, base: base, preview: starting, anchor: initialAnchor, worldAnchor: initialWorldAnchor, recentVelocity: nil)
            drag = tracking(input, from: started)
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
                    let resolvedVelocity = effectiveReleaseVelocity(release: velocity, at: time, recent: current.recentVelocity)
                    let settled = CanvasInertia(from: current.preview, at: time, velocity: resolvedVelocity, contentBounds: contentBounds, rubberBand: rubberBand)
                    inertia = settled
                    let destination = settled?.applied ?? current.preview.constrained(to: contentBounds)
                    viewport = snapToGrid && settled == nil ? destination.snapped(to: canvasStyle.grid.spacing) : destination
                case .pan:
                    let destination = current.preview.constrained(to: contentBounds)
                    viewport = snapToGrid ? destination.snapped(to: canvasStyle.grid.spacing) : destination
                case .transform:
                    let projected = projectTransform(input, from: current)
                    viewport = projected.constrained(to: contentBounds)
                }
            default: break
            }
        default: break
        }
    }

    private func effectiveReleaseVelocity(release: CGVector, at timestamp: TimeInterval, recent: (vector: CGVector, timestamp: TimeInterval)?) -> CGVector {
        let validRelease = release.finiteOrZero
        let releaseSpeed = hypot(validRelease.dx, validRelease.dy)
        return switch (releaseSpeed > 1, recent) {
        case (true, _): validRelease
        case (false, let sample?) where timestamp - sample.timestamp <= 0.08: sample.vector
        default: validRelease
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
        zoomFlight = nil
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
        case (true, .escape, _) where drag != nil || wheel != nil || inertia != nil || zoomFlight != nil:
            cancelNavigation()
            return .handled
        case (true, _, let action?) where action.isAvailable(in: navigation) && drag == nil:
            return triggerZoomAction(action) ? .handled : .ignored
        case (true, .home, _) where drag == nil:
            let homeTarget =
                contentBounds.flatMap { viewport.fitted(to: $0, policy: fit) } ?? viewport.centering(on: .zero, scale: 1)
            return navigate(to: homeTarget.constrained(to: contentBounds)) ? .handled : .ignored
        case (true, _, _) where navigation.contains(.pan) && drag == nil && key.modifiers.isSubset(of: [.shift, .numericPad]):
            let multiplier: CGFloat = key.modifiers.contains(.shift) ? 5 : 1
            let line = wheelPolicy.panPointsPerLine
            let translation: CGSize =
                switch key.key {
                case .leftArrow: CGSize(width: line.width * multiplier, height: 0)
                case .rightArrow: CGSize(width: -line.width * multiplier, height: 0)
                case .upArrow: CGSize(width: 0, height: line.height * multiplier)
                case .downArrow: CGSize(width: 0, height: -line.height * multiplier)
                default: .zero
                }
            let destination = viewport.translated(by: translation).constrained(to: contentBounds)
            return navigate(to: snapToGrid ? destination.snapped(to: canvasStyle.grid.spacing) : destination) ? .handled : .ignored
        default: return .ignored
        }
    }

    private func target(for action: CanvasZoomAction, anchor: CGPoint? = nil) -> CanvasViewport {
        action.applying(to: viewport, content: contentBounds, fit: fit, step: canvasStyle.zoomStepFactor, anchor: anchor)
    }

    @discardableResult private func triggerZoomAction(_ action: CanvasZoomAction, anchor: CGPoint? = nil) -> Bool {
        let baseViewport = zoomFlight?.targetViewport ?? viewport
        let destination = action.applying(to: baseViewport, content: contentBounds, fit: fit, step: canvasStyle.zoomStepFactor, anchor: anchor)
        let animates = allowsAnimatedZoom && destination != viewport && destination.scale != viewport.scale
        switch (action, animates) {
        case (.zoomIn, true), (.zoomOut, true), (.fit, true):
            let now = CACurrentMediaTime()
            let inheritedVelocity: Double =
                switch zoomFlight {
                case let active?: active.spring.logVelocity(at: max(0, now - active.startedAt))
                case nil: 0
                }
            let zoomAnchor = anchor.flatMap { $0.isFinite ? $0 : nil } ?? viewport.center
            switch LogZoomSpring(startScale: viewport.scale, targetScale: destination.scale, anchor: zoomAnchor, initialLogVelocity: inheritedVelocity, spring: theme.motion.snappy) {
            case let spring? where spring.settlingDuration > 0:
                inertia = nil
                wheel = nil
                onNavigation?()
                zoomFlight = CanvasZoomFlight(spring: spring, startedAt: now, targetViewport: destination, applied: viewport)
                return true
            default: return navigate(to: destination)
            }
        default: return navigate(to: destination)
        }
    }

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
        let anchor = current.anchor ?? input.anchor.flatMap { $0.isFinite ? $0 : nil }
        let worldAnchor = current.worldAnchor ?? anchor.map { $0.applying(current.base.viewportToWorld) }.flatMap { $0.isFinite ? $0 : nil }
        let updated = CanvasDrag(source: current.source, origin: current.origin, base: current.base, preview: current.preview, anchor: anchor, worldAnchor: worldAnchor, recentVelocity: current.recentVelocity)
        let preview =
            switch input {
            case .pan: input.projected(from: current.base, anchor: anchor).constrained(to: contentBounds, rubberBand: rubberBand)
            case .transform: projectTransform(input, from: updated).constrained(to: contentBounds, rubberBand: rubberBand)
            }
        let velocitySample: (vector: CGVector, timestamp: TimeInterval)? =
            switch input {
            case .pan(_, _, let velocity, let timestamp):
                {
                    let valid = velocity.finiteOrZero
                    return hypot(valid.dx, valid.dy) > 1 ? (valid, timestamp) : current.recentVelocity
                }()
            case .transform: nil
            }
        return CanvasDrag(source: current.source, origin: current.origin, base: current.base, preview: preview, anchor: anchor, worldAnchor: worldAnchor, recentVelocity: velocitySample)
    }

    private func projectTransform(_ input: CanvasGesture, from current: CanvasDrag) -> CanvasViewport {
        switch input {
        case .transform(let scaleFactor, let rotationDelta, let liveAnchor):
            let focalPoint = liveAnchor.flatMap { $0.isFinite ? $0 : nil } ?? current.anchor ?? current.base.center
            let pinnedWorld = current.worldAnchor ?? focalPoint.applying(current.base.viewportToWorld)
            let targetScale = min(max(current.base.scale * (scaleFactor > 0 ? scaleFactor : 1), current.base.scaleRange.lowerBound), current.base.scaleRange.upperBound)
            let targetRotation = current.base.rotation + rotationDelta
            return current.base.placing(pinnedWorld, at: focalPoint, scale: targetScale, rotation: targetRotation, followsFit: false)
                ?? input.projected(from: current.base, anchor: focalPoint)
        case .pan: return input.projected(from: current.base, anchor: current.anchor)
        }
    }

    private func advanceInertia(at timestamp: TimeInterval) {
        switch inertia {
        case var active? where allowsInertia && active.applied == viewport:
            let elapsed = max(0, timestamp - active.startedAt)
            let next = active.viewport(at: elapsed)
            active.applied = elapsed >= active.duration && snapToGrid ? next.snapped(to: canvasStyle.grid.spacing) : next
            inertia = elapsed >= active.duration ? nil : active
            viewport = active.applied
        case .some: cancelInertia()
        case nil: break
        }
    }

    private func advanceZoomFlight(at timestamp: TimeInterval) {
        switch zoomFlight {
        case var active? where allowsAnimatedZoom && active.applied == viewport:
            let elapsed = max(0, timestamp - active.startedAt)
            let settled = active.spring.isSettled(at: elapsed)
            let next =
                settled
                ? active.targetViewport
                : viewport.transformed(to: active.spring.scale(at: elapsed), anchoredAt: active.spring.anchor).constrained(to: contentBounds)
            active.applied = next
            zoomFlight = settled ? nil : active
            viewport = next
        case .some: zoomFlight = nil
        case nil: break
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
                zoomFlight = nil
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
        navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, grid: CanvasGridPolicy? = nil, snapToGrid: Bool = false, onNavigation: (() -> Void)? = nil,
        onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        self.init(
            viewport: viewport, contentBounds: contentBounds, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation, wheelPolicy: wheelPolicy,
            snapToGrid: snapToGrid, onNavigation: onNavigation, onSelection: onSelection, background: { CanvasDotGrid(viewport: $0, policy: grid) }, content: content)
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
    @Environment(\.effectiveColorSchemeContrast) private var contrast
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
        let pattern: FieldEffect.GridPattern = pixels ? .grid : activePolicy.pattern
        let worldStep = pixels ? CGFloat(1) : resolvedWorldStep(for: activePolicy)
        let screenStep = worldStep * viewport.scale
        let radius = min(activePolicy.diameter, screenStep) / 2
        let baseColor = activePolicy.color ?? theme.colors.border.color(for: colorScheme, contrast: contrast).swiftUIColor
        let tint = baseColor.opacity(activePolicy.opacity)

        SwiftUI.Canvas(opaque: false, rendersAsynchronously: false) { graphics, size in
            let validViewport = size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0 && worldStep.isFinite && worldStep > 0 && screenStep.isFinite && screenStep > 0
            switch validViewport {
            case false: ()
            case true:
                let drawBounds = CGRect(origin: .zero, size: size)
                let visibleWorld = viewport.visibleWorldBounds(in: drawBounds, margin: max(screenStep * 2, 16))
                switch visibleWorld.isNull {
                case true: ()
                case false:
                    Self.drawPattern(
                        pattern, in: graphics, visibleWorld: visibleWorld, worldStep: worldStep, transform: viewport.worldToViewport, radius: radius, strokeWidth: activePolicy.strokeWidth,
                        tint: tint)
                }
            }
        }.clipped().allowsHitTesting(false).accessibilityHidden(true)
    }

    private func resolvedWorldStep(for activePolicy: CanvasGridPolicy) -> CGFloat {
        let base = activePolicy.spacing * viewport.scale
        switch base {
        case _ where base.isFinite && base > 0:
            let power = max(0, ceil(log2(activePolicy.minimumSpacing) - log2(base)))
            let step = activePolicy.spacing * exp2(power)
            return step.isFinite && step > 0 ? step : activePolicy.spacing
        default: return activePolicy.spacing
        }
    }

    private static func drawPattern(
        _ pattern: FieldEffect.GridPattern, in graphics: GraphicsContext, visibleWorld: CGRect, worldStep: CGFloat, transform: CGAffineTransform, radius: CGFloat, strokeWidth: CGFloat, tint: Color
    ) {
        let maxIndexSpan = 512
        let rawCols = Int(ceil(visibleWorld.width / worldStep)) + 2
        let rawRows = Int(ceil(visibleWorld.height / worldStep)) + 2
        let strideStep = max(1, max(rawCols, rawRows) / maxIndexSpan)
        let effectiveStep = worldStep * CGFloat(strideStep)
        let startX = Int(floor(visibleWorld.minX / effectiveStep))
        let endX = Int(ceil(visibleWorld.maxX / effectiveStep))
        let startY = Int(floor(visibleWorld.minY / effectiveStep))
        let endY = Int(ceil(visibleWorld.maxY / effectiveStep))

        switch (startX <= endX && startY <= endY, pattern) {
        case (false, _): ()
        case (true, .dots):
            let diameter = max(0.5, radius * 2)
            let path = Path { path in
                (startY...endY).forEach { iy in
                    let wy = CGFloat(iy) * effectiveStep
                    (startX...endX).forEach { ix in
                        let projected = CGPoint(x: CGFloat(ix) * effectiveStep, y: wy).applying(transform)
                        path.addEllipse(in: CGRect(x: projected.x - radius, y: projected.y - radius, width: diameter, height: diameter))
                    }
                }
            }
            graphics.fill(path, with: .color(tint))
        case (true, .grid):
            let minY = CGFloat(startY) * effectiveStep
            let maxY = CGFloat(endY) * effectiveStep
            let minX = CGFloat(startX) * effectiveStep
            let maxX = CGFloat(endX) * effectiveStep
            let path = Path { path in
                (startX...endX).forEach { ix in
                    let wx = CGFloat(ix) * effectiveStep
                    path.move(to: CGPoint(x: wx, y: minY).applying(transform))
                    path.addLine(to: CGPoint(x: wx, y: maxY).applying(transform))
                }
                (startY...endY).forEach { iy in
                    let wy = CGFloat(iy) * effectiveStep
                    path.move(to: CGPoint(x: minX, y: wy).applying(transform))
                    path.addLine(to: CGPoint(x: maxX, y: wy).applying(transform))
                }
            }
            graphics.stroke(path, with: .color(tint), lineWidth: max(0.5, strokeWidth))
        case (true, .checker):
            let path = Path { path in
                (startY..<endY).forEach { iy in
                    let wy = CGFloat(iy) * effectiveStep
                    (startX..<endX).forEach { ix in
                        switch (ix + iy).isMultiple(of: 2) {
                        case true:
                            let wx = CGFloat(ix) * effectiveStep
                            let corners = [
                                CGPoint(x: wx, y: wy), CGPoint(x: wx + effectiveStep, y: wy), CGPoint(x: wx + effectiveStep, y: wy + effectiveStep), CGPoint(x: wx, y: wy + effectiveStep)
                            ].map { $0.applying(transform) }
                            path.addLines(corners)
                            path.closeSubpath()
                        case false: ()
                        }
                    }
                }
            }
            graphics.fill(path, with: .color(tint))
        case (true, .brick):
            let minX = CGFloat(startX) * effectiveStep
            let maxX = CGFloat(endX) * effectiveStep
            let path = Path { path in
                (startY...endY).forEach { iy in
                    let wy = CGFloat(iy) * effectiveStep
                    path.move(to: CGPoint(x: minX, y: wy).applying(transform))
                    path.addLine(to: CGPoint(x: maxX, y: wy).applying(transform))
                    let stagger: CGFloat = iy.isMultiple(of: 2) ? 0 : effectiveStep * 0.5
                    (startX...endX).forEach { ix in
                        let wx = CGFloat(ix) * effectiveStep + stagger
                        path.move(to: CGPoint(x: wx, y: wy).applying(transform))
                        path.addLine(to: CGPoint(x: wx, y: wy + effectiveStep).applying(transform))
                    }
                }
            }
            graphics.stroke(path, with: .color(tint), lineWidth: max(0.5, strokeWidth))
        case (true, .hexagon):
            let hexH = sqrt(3.0) * effectiveStep
            let hexW = 1.5 * effectiveStep
            let cStart = Int(floor(visibleWorld.minX / hexW)) - 1
            let cEnd = Int(ceil(visibleWorld.maxX / hexW)) + 1
            let rStart = Int(floor(visibleWorld.minY / hexH)) - 1
            let rEnd = Int(ceil(visibleWorld.maxY / hexH)) + 1
            let offsets: [CGPoint] = (0..<6).map { index in
                let angle = CGFloat(index) * .pi / 3
                return CGPoint(x: cos(angle) * effectiveStep, y: sin(angle) * effectiveStep)
            }
            let path = Path { path in
                switch cStart <= cEnd && rStart <= rEnd {
                case false: ()
                case true:
                    (rStart...rEnd).forEach { row in
                        (cStart...cEnd).forEach { col in
                            let cx = CGFloat(col) * hexW
                            let cy = CGFloat(row) * hexH + (col.isMultiple(of: 2) ? 0 : hexH * 0.5)
                            let vertices = offsets.map { CGPoint(x: cx + $0.x, y: cy + $0.y).applying(transform) }
                            path.addLines(vertices)
                            path.closeSubpath()
                        }
                    }
                }
            }
            graphics.stroke(path, with: .color(tint), lineWidth: max(0.5, strokeWidth))
        case (true, .triangle):
            let triH = sqrt(3.0) * 0.5 * effectiveStep
            let rStart = Int(floor(visibleWorld.minY / triH)) - 1
            let rEnd = Int(ceil(visibleWorld.maxY / triH)) + 1
            let cStart = Int(floor(visibleWorld.minX / effectiveStep)) - 1
            let cEnd = Int(ceil(visibleWorld.maxX / effectiveStep)) + 1
            let path = Path { path in
                switch cStart <= cEnd && rStart <= rEnd {
                case false: ()
                case true:
                    (rStart...rEnd).forEach { row in
                        let y0 = CGFloat(row) * triH
                        let y1 = y0 + triH
                        let shift: CGFloat = row.isMultiple(of: 2) ? 0 : effectiveStep * 0.5
                        let minX = CGFloat(cStart) * effectiveStep + shift
                        let maxX = CGFloat(cEnd) * effectiveStep + shift
                        path.move(to: CGPoint(x: minX, y: y0).applying(transform))
                        path.addLine(to: CGPoint(x: maxX, y: y0).applying(transform))
                        (cStart...cEnd).forEach { col in
                            let x0 = CGFloat(col) * effectiveStep + shift
                            path.move(to: CGPoint(x: x0, y: y0).applying(transform))
                            path.addLine(to: CGPoint(x: x0 + effectiveStep * 0.5, y: y1).applying(transform))
                            path.move(to: CGPoint(x: x0, y: y0).applying(transform))
                            path.addLine(to: CGPoint(x: x0 - effectiveStep * 0.5, y: y1).applying(transform))
                        }
                    }
                }
            }
            graphics.stroke(path, with: .color(tint), lineWidth: max(0.5, strokeWidth))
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
