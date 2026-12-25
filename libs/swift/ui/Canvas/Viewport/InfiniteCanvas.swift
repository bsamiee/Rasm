internal import Algorithms
internal import AppKit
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

public struct CanvasNavigation: OptionSet, Sendable {
    public static let pan = Self(rawValue: 1 << 0)
    public static let magnify = Self(rawValue: 1 << 1)
    public static let rotate = Self(rawValue: 1 << 2)
    public static let wheel = Self(rawValue: 1 << 3)
    public static let keyboard = Self(rawValue: 1 << 4)
    public static let pointer: Self = [.pan, .magnify, .rotate, .wheel]
    public static let standard: Self = [.pointer, .keyboard]

    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }
}

private enum CanvasGesture: Equatable {
    enum Source: Hashable {
        case pointer
        case touch
        case transform
    }

    case pan(Source, CGSize, CGVector, TimeInterval)
    case transform(CGFloat, Angle, CGPoint?)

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

        var end: TimeInterval { arrival + (settle?.restDuration ?? 0) }

        func position(at elapsed: TimeInterval, coasting: CGFloat) -> CGFloat { elapsed < arrival ? coasting : boundary + (settle?.residual(at: elapsed - arrival) ?? 0) }
    }

    private let origin: CanvasViewport
    let startedAt: TimeInterval
    var applied: CanvasViewport
    private let coast: CanvasCoast
    private let horizontal: Edge?
    private let vertical: Edge?
    let duration: TimeInterval

    init?(from viewport: CanvasViewport, at time: TimeInterval, velocity: CGVector, region: CGRect?, rubberBand: RubberBand?) {
        let speed = velocity.finiteOrZero
        let coast = CanvasCoast(initialVelocity: speed)
        let limits = viewport.offsetLimits(for: region)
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
    @State private var wheelTravel: (position: CanvasViewport, applied: CanvasViewport)?
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.canvasReservedKeys) private var reservedKeys
    @Environment(\.canvasReservedModifiers) private var reservedModifiers

    private let contentBounds: CGRect?
    private let limits: CanvasLimits
    private let presentation: CanvasViewportPresentation
    private let fit: CanvasFit
    private let rubberBand: RubberBand?
    private let isNavigationEnabled: Bool
    private let navigation: CanvasNavigation
    private let requestedWheelPolicy: CanvasWheelPolicy?
    private let shortcuts: CanvasZoomShortcuts
    private let requestedGrid: CanvasGridPolicy?
    private let snapping: CanvasSnapping
    private let onSelection: ((CGPoint) -> Void)?
    private let onNavigation: (() -> Void)?
    private let background: (CanvasViewport) -> Background
    private let content: (CanvasViewport) -> Content

    public init(
        viewport: Binding<CanvasViewport>, contentBounds: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true,
        navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(), grid: CanvasGridPolicy? = nil, snapping: CanvasSnapping = .free,
        onNavigation: (() -> Void)? = nil, onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder background: @escaping (CanvasViewport) -> Background,
        @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        self.init(
            viewport: viewport, presentation: .live, contentBounds: contentBounds, limits: limits, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation,
            wheelPolicy: wheelPolicy, shortcuts: shortcuts, grid: grid, snapping: snapping, onNavigation: onNavigation, onSelection: onSelection, background: background, content: content)
    }

    init(
        viewport: Binding<CanvasViewport>, presentation: CanvasViewportPresentation, contentBounds: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = .init(),
        rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true, navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(),
        grid: CanvasGridPolicy? = nil, snapping: CanvasSnapping = .free, onNavigation: (() -> Void)? = nil, onSelection: ((CGPoint) -> Void)? = nil,
        @ContentBuilder background: @escaping (CanvasViewport) -> Background, @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        _viewport = viewport
        self.presentation = presentation
        self.contentBounds = contentBounds
        self.limits = limits
        self.fit = fit
        self.rubberBand = rubberBand
        self.isNavigationEnabled = isNavigationEnabled
        self.navigation = navigation
        requestedWheelPolicy = wheelPolicy
        self.shortcuts = shortcuts
        requestedGrid = grid
        self.snapping = snapping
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

    private var region: CGRect? { limits.region(around: contentBounds) }

    private var activeViewport: CanvasViewport { navigable && drag?.origin == viewport ? drag.map(rendered) ?? viewport : viewport }

    private var contentViewport: CanvasViewport? {
        switch presentation {
        case .live: activeViewport
        case .presented(let viewport): viewport
        }
    }

    private func worldStep(in position: CanvasViewport) -> CGFloat? { snapping.worldStep(in: position, grid: requestedGrid ?? canvasStyle.grid) }

    private func snapped(_ position: CanvasViewport) -> CanvasViewport { worldStep(in: position).map { position.snapped(to: $0, within: region) } ?? position }

    private func stepped(toward target: CanvasViewport) -> CanvasViewport {
        let reached = worldStep(in: viewport).map { viewport.advanced(toward: target, covering: $0) } ?? target
        return snapped(reached.constrained(to: region)).keepingFit(of: viewport)
    }

    private func rendered(_ drag: CanvasDrag) -> CanvasViewport { drag.source == .transform ? drag.preview : snapped(drag.preview) }

    // --- [PRESENTATION]

    public var body: some View {
        let animating = (inertia != nil && allowsInertia) || (zoomFlight != nil && allowsAnimatedZoom)
        let displayed = contentViewport
        let requested = activeViewport
        CanvasPlacementLayout(viewport: displayed ?? requested) { displayed.map { viewport in content(viewport).environment(\.layoutDirection, layoutDirection) } }.environment(
            \.canvasPlacementViewport, displayed
        ).environment(\.canvasFit, fit).environment(\.canvasLimits, limits).background {
            Color.clear.overlay { background(requested) }.contentShape(.interaction, Rectangle()).pointerDrag(
                .init(minimumDistance: canvasStyle.panDragMinimumDistance), coordinateSpace: .canvasViewport, isEnabled: navigable && navigation.contains(.pan),
                shouldBegin: { _ in reservedModifiers.isDisjoint(with: EventModifiers(appKitFlags: NSEvent.modifierFlags)) }, onTransition: receivePointerDrag
            ).gesture(touchPanGesture, isEnabled: navigable && navigation.contains(.pan)).simultaneousGesture(selectionGesture, isEnabled: navigable && onSelection != nil)
        }.simultaneousGesture(transformGesture, isEnabled: navigable && !navigation.isDisjoint(with: [.magnify, .rotate])).background {
            TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: !animating)) { frame in
                Color.clear.onChange(of: frame.date) {
                    let now = CACurrentMediaTime()
                    advanceInertia(at: now)
                    advanceZoomFlight(at: now)
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.coordinateSpace(.canvasViewport).environment(\.layoutDirection, .leftToRight).contentShape(Rectangle()).clipped().onRoutedWheel(handleScroll).focusable(
            canNavigateWithKeyboard, interactions: .edit
        ).focused($focused).onKeyPress { handleKey($0) }.accessibilityValue(Text(Double(viewport.scale), format: .percent.precision(.fractionLength(0)))).accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: triggerZoomAction(.zoomIn)
            case .decrement: triggerZoomAction(.zoomOut)
            @unknown default: break
            }
        }.accessibilityZoomAction { gesture in triggerZoomAction(gesture.direction == .zoomIn ? .zoomIn : .zoomOut, at: gesture.point) }.accessibilityScrollAction(turnPage).accessibilityActions {
            ForEach(navigable ? CanvasZoomAction.allCases.filter { action in target(for: action) != viewport } : [], id: \.self) { action in Button(action.controls.title) { triggerZoomAction(action) }
            }
        }.onGeometryChange(for: CGSize.self, of: \.size) { size in resize(to: size, backingScale: displayScale) }.onChange(of: displayScale) { _, scale in
            resize(to: viewport.viewportSize, backingScale: scale)
        }.onChange(of: contentBounds) { resize(to: viewport.viewportSize, backingScale: displayScale) }.onChange(of: fit) { resize(to: viewport.viewportSize, backingScale: displayScale) }.onChange(
            of: limits
        ) { resize(to: viewport.viewportSize, backingScale: displayScale) }.onChange(of: touchOwner, endReleasedGesture).onChange(of: transformOwner, endReleasedGesture).onChange(of: allowsInertia) {
            _, allowed in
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

    private func resize(to size: CGSize, backingScale: CGFloat) { viewport = viewport.resized(to: size, backingScale: backingScale, contentBounds: contentBounds, limits: limits, fit: fit) }

    // --- [GESTURES]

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
                        return rendered(previous)
                    }()
                case nil: viewport
                }
            (starting == viewport ? nil : $viewport)?.wrappedValue = starting
            let base = starting.removingRubberBand(rubberBand, within: region)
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
                case .pan(_, _, let velocity, let time):
                    let released = effectiveReleaseVelocity(release: velocity, at: time, recent: current.recentVelocity)
                    var coast = allowsInertia ? CanvasInertia(from: current.preview, at: time, velocity: released, region: region, rubberBand: rubberBand) : nil
                    let destination = snapped(coast == nil ? current.preview.constrained(to: region) : current.preview)
                    coast?.applied = destination
                    inertia = coast
                    viewport = destination
                case .transform: viewport = projectTransform(input, from: current).constrained(to: region)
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

    private func tracking(_ input: CanvasGesture, from current: CanvasDrag) -> CanvasDrag {
        let anchor = current.anchor ?? input.anchor.flatMap { $0.isFinite ? $0 : nil }
        let worldAnchor = current.worldAnchor ?? anchor.map { $0.applying(current.base.viewportToWorld) }.flatMap { $0.isFinite ? $0 : nil }
        let updated = CanvasDrag(
            source: current.source, origin: current.origin, base: current.base, preview: current.preview, anchor: anchor, worldAnchor: worldAnchor, recentVelocity: current.recentVelocity)
        let preview =
            switch input {
            case .pan: input.projected(from: current.base, anchor: anchor).constrained(to: region, rubberBand: rubberBand)
            case .transform: projectTransform(input, from: updated).constrained(to: region, rubberBand: rubberBand)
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
            return current.base.placing(pinnedWorld, at: focalPoint, scale: targetScale, rotation: targetRotation, followsFit: false) ?? input.projected(from: current.base, anchor: focalPoint)
        case .pan: return input.projected(from: current.base, anchor: current.anchor)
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

    private func handleScroll(_ delivery: WheelDelivery) -> Bool {
        switch delivery {
        case .interrupted:
            wheel = nil
            return false
        case .packet(let sample, _, let anchor, let onset?) where navigable && drag == nil && navigation.contains(.wheel):
            let mode = CanvasWheelMode(onset, at: anchor, policy: wheelPolicy)
            let travel = traveled(by: sample, mode: mode, policy: wheelPolicy)
            let accepted: CanvasWheelMode? =
                switch mode {
                case .pan where navigation.contains(.pan) && travel.moves: mode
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
                wheelTravel = (travel.position, travel.applied)
                viewport = travel.applied
                return true
            case nil: return false
            }
        case .packet(let sample, _, _, nil):
            switch wheel {
            case let active? where navigable:
                let travel = traveled(by: sample, mode: active.mode, policy: active.policy)
                switch (sample.timing.stage, active.mode) {
                case (.gesture(.cancelled), _), (.momentum(.ended), _), (.momentum(.cancelled), _), (.gesture(.ended), .zoom): wheel = nil
                default: break
                }
                wheelTravel = (travel.position, travel.applied)
                switch travel.applied == viewport ? nil : travel.applied {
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

    private func traveled(by sample: WheelEvent, mode: CanvasWheelMode, policy: CanvasWheelPolicy) -> (position: CanvasViewport, applied: CanvasViewport, moves: Bool) {
        switch (mode, sample.unit, sample.timing.stage) {
        case (.pan, .lines, .impulse):
            let applied = stepped(toward: mode.applying(sample, to: viewport, policy: policy))
            return (applied, applied, applied != viewport)
        case (.pan, _, _):
            let origin = wheelTravel.flatMap { $0.applied == viewport ? $0.position : nil } ?? viewport
            let position = mode.applying(sample, to: origin, policy: policy).constrained(to: region).keepingFit(of: origin)
            return (position, snapped(position), position != origin)
        case (.zoom, _, _):
            let position = mode.applying(sample, to: viewport, policy: policy).constrained(to: region)
            return (position, position, position != viewport)
        }
    }

    // --- [COMMANDS]

    private func handleKey(_ key: KeyPress) -> KeyPress.Result {
        switch (canNavigateWithKeyboard, key.key, shortcuts.action(for: key.key, key.modifiers)) {
        case (true, let pressed, _) where reservedKeys.contains(pressed): return .ignored
        case (true, .escape, _) where drag != nil || wheel != nil || inertia != nil || zoomFlight != nil:
            cancelNavigation()
            return .handled
        case (true, _, let action?) where action.isAvailable(in: navigation) && drag == nil: return triggerZoomAction(action) ? .handled : .ignored
        case (true, .home, _) where drag == nil:
            let homeTarget = contentBounds.flatMap { viewport.fitted(to: $0, policy: fit) } ?? viewport.centering(on: .zero, scale: 1)
            return navigate(to: homeTarget.constrained(to: region)) ? .handled : .ignored
        case (true, _, _) where navigation.contains(.pan) && drag == nil && key.modifiers.chord.isSubset(of: .shift):
            let multiplier: CGFloat = key.modifiers.contains(.shift) ? 5 : 1
            let line = wheelPolicy.panPointsPerLine
            let translation: CGSize? =
                switch key.key {
                case .leftArrow: CGSize(width: line.width * multiplier, height: 0)
                case .rightArrow: CGSize(width: -line.width * multiplier, height: 0)
                case .upArrow: CGSize(width: 0, height: line.height * multiplier)
                case .downArrow: CGSize(width: 0, height: -line.height * multiplier)
                default: nil
                }
            return translation.map { navigate(to: stepped(toward: viewport.translated(by: $0))) } == true ? .handled : .ignored
        default: return .ignored
        }
    }

    private func turnPage(toward edge: SwiftUI.Edge) {
        let page = viewport.viewportSize
        let travel: CGSize =
            switch edge {
            case .top: CGSize(width: 0, height: page.height)
            case .bottom: CGSize(width: 0, height: -page.height)
            case .leading: CGSize(width: page.width, height: 0)
            case .trailing: CGSize(width: -page.width, height: 0)
            }
        navigate(to: navigation.contains(.pan) ? stepped(toward: viewport.translated(by: travel)) : viewport)
    }

    private func target(for action: CanvasZoomAction, at anchor: CGPoint? = nil) -> CanvasViewport {
        action.isAvailable(in: navigation)
            ? action.applying(to: zoomFlight?.targetViewport ?? viewport, content: contentBounds, limits: limits, fit: fit, step: canvasStyle.zoomStepFactor, anchor: anchor) : viewport
    }

    @discardableResult private func triggerZoomAction(_ action: CanvasZoomAction, at anchor: CGPoint? = nil) -> Bool {
        let destination = target(for: action, at: anchor)
        let animates = allowsAnimatedZoom && destination != viewport && destination.scale != viewport.scale
        switch (action, animates) {
        case (.zoomIn, true), (.zoomOut, true), (.fit, true):
            let now = CACurrentMediaTime()
            let inheritedVelocity: Double =
                switch zoomFlight {
                case let active?: active.spring.logVelocity(at: max(0, now - active.startedAt))
                case nil: 0
                }
            let center = viewport.fixedPoint(scalingTo: destination)
            switch LogZoomSpring(startScale: viewport.scale, targetScale: destination.scale, anchor: center, initialLogVelocity: inheritedVelocity, spring: theme.motion.snappy) {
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

    // --- [MOTION]

    private func advanceInertia(at timestamp: TimeInterval) {
        switch inertia {
        case var active? where allowsInertia && active.applied == viewport:
            let elapsed = max(0, timestamp - active.startedAt)
            let settled = elapsed >= active.duration
            let position = active.viewport(at: elapsed)
            active.applied = snapped(settled ? position.constrained(to: region) : position)
            inertia = settled ? nil : active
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
            let next = settled ? active.targetViewport : active.targetViewport.transformed(to: active.spring.scale(at: elapsed), anchoredAt: active.spring.anchor).constrained(to: region)
            active.applied = next
            zoomFlight = settled ? nil : active
            viewport = next
        case .some: zoomFlight = nil
        case nil: break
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
        let constrained = previous.constrained(to: region)
        switch viewport == previous && constrained != previous {
        case true: viewport = constrained
        case false: ()
        }
    }
}

extension InfiniteCanvas where Background == CanvasDotGrid {
    public init(
        viewport: Binding<CanvasViewport>, contentBounds: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil, isNavigationEnabled: Bool = true,
        navigation: CanvasNavigation = .standard, wheelPolicy: CanvasWheelPolicy? = nil, shortcuts: CanvasZoomShortcuts = .init(), grid: CanvasGridPolicy? = nil, snapping: CanvasSnapping = .free,
        onNavigation: (() -> Void)? = nil, onSelection: ((CGPoint) -> Void)? = nil, @ContentBuilder content: @escaping (CanvasViewport) -> Content
    ) {
        self.init(
            viewport: viewport, contentBounds: contentBounds, limits: limits, fit: fit, rubberBand: rubberBand, isNavigationEnabled: isNavigationEnabled, navigation: navigation,
            wheelPolicy: wheelPolicy, shortcuts: shortcuts, grid: grid, snapping: snapping, onNavigation: onNavigation, onSelection: onSelection,
            background: { CanvasDotGrid(viewport: $0, policy: grid) }, content: content)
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
        let pattern: FieldEffect.GridPattern = viewport.showsPixelGrid ? .grid : activePolicy.pattern
        let worldStep = activePolicy.worldStep(in: viewport)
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
                case false: Self.drawPattern(pattern, in: graphics, visibleWorld: visibleWorld, worldStep: worldStep, viewport: viewport, radius: radius, policy: activePolicy, tint: tint)
                }
            }
        }.clipped().allowsHitTesting(false).accessibilityHidden(true)
    }

    private static func drawPattern(
        _ pattern: FieldEffect.GridPattern, in graphics: GraphicsContext, visibleWorld: CGRect, worldStep: CGFloat, viewport: CanvasViewport, radius: CGFloat, policy: CanvasGridPolicy, tint: Color
    ) {
        let minimumPitch = max(visibleWorld.width, visibleWorld.height) / CGFloat(policy.maximumVisibleIntervals)
        let matchedPitch = worldStep * max(1, ceil(minimumPitch / worldStep))
        let pitch = matchedPitch.isFinite ? matchedPitch : max(minimumPitch, worldStep)
        let xStep = pattern == .hexagon ? 1.5 * pitch : pitch
        let yStep: CGFloat =
            switch pattern {
            case .hexagon: sqrt(3.0) * pitch
            case .triangle: sqrt(3.0) * 0.5 * pitch
            default: pitch
            }
        func axis(_ lower: CGFloat, length: CGFloat, step: CGFloat) -> (indices: ClosedRange<Int>, first: CGFloat, odd: Bool)? {
            let period = step * 2
            let phase = lower.truncatingRemainder(dividingBy: period)
            let local = phase < 0 ? phase + period : phase
            let first = local.truncatingRemainder(dividingBy: step)
            return Int(exactly: ceil((length + first) / step)).map { count in (0...max(0, count), -first, local >= step) }
        }
        switch (axis(visibleWorld.minX, length: visibleWorld.width, step: xStep), axis(visibleWorld.minY, length: visibleWorld.height, step: yStep)) {
        case (let columns?, let rows?):
            let origin = visibleWorld.origin.applying(viewport.worldToViewport)
            let local = CGAffineTransform(translationX: origin.x, y: origin.y).rotated(by: viewport.rotation.radians).scaledBy(x: viewport.scale, y: viewport.scale)
            let dotRadius = max(0.5 / viewport.scale, radius * 2 / viewport.scale) * 0.5
            let left = columns.first
            let right = left + CGFloat(columns.indices.upperBound) * xStep
            let top = rows.first
            let bottom = top + CGFloat(rows.indices.upperBound) * yStep
            let vertices: [CGPoint] =
                pattern == .hexagon
                ? (0..<6).map { index in
                    let angle = CGFloat(index) * .pi / 3
                    return CGPoint(x: cos(angle) * pitch, y: sin(angle) * pitch)
                } : []
            let path = Path { path in
                rows.indices.forEach { row in
                    let y = top + CGFloat(row) * yStep
                    let oddRow = row.isMultiple(of: 2) == rows.odd
                    switch pattern {
                    case .grid, .triangle, .brick: path.addLines([CGPoint(x: left, y: y), CGPoint(x: right + pitch / 2, y: y)])
                    default: ()
                    }
                    let columnCount = pattern == .grid && row != rows.indices.lowerBound ? 0 : columns.indices.count
                    (0..<columnCount).forEach { column in
                        let x = left + CGFloat(column) * xStep
                        let oddColumn = column.isMultiple(of: 2) == columns.odd
                        switch pattern {
                        case .dots: path.addEllipse(in: CGRect(x: x - dotRadius, y: y - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
                        case .grid: path.addLines([CGPoint(x: x, y: top), CGPoint(x: x, y: bottom)])
                        case .checker where oddColumn == oddRow: path.addRect(CGRect(x: x, y: y, width: xStep, height: yStep))
                        case .checker: ()
                        case .brick:
                            let start = x + (oddRow ? pitch / 2 : 0)
                            path.addLines([CGPoint(x: start, y: y), CGPoint(x: start, y: y + yStep)])
                        case .hexagon:
                            let center = y + (oddColumn ? yStep / 2 : 0)
                            path.addLines(vertices.map { CGPoint(x: x + $0.x, y: center + $0.y) })
                            path.closeSubpath()
                        case .triangle:
                            let start = x + (oddRow ? pitch / 2 : 0)
                            path.addLines([CGPoint(x: start - pitch / 2, y: y + yStep), CGPoint(x: start, y: y), CGPoint(x: start + pitch / 2, y: y + yStep)])
                        }
                    }
                }
            }.applying(local)
            switch pattern {
            case .dots, .checker: graphics.fill(path, with: .color(tint))
            case .grid, .brick, .hexagon, .triangle: graphics.stroke(path, with: .color(tint), lineWidth: max(0.5, policy.strokeWidth))
            }
        default: ()
        }
    }
}

public struct CanvasZoomControls: View {
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.theme) private var theme
    @Environment(\.canvasFit) private var inheritedFit
    @Environment(\.canvasLimits) private var inheritedLimits
    @Binding private var viewport: CanvasViewport
    private let bounds: CGRect?
    private let contentBounds: CGRect?
    private let limits: CanvasLimits?
    private let fit: CanvasFit?
    private let requestedPresets: [CGFloat]?
    private let requestedStepFactor: CGFloat?

    public init(
        viewport: Binding<CanvasViewport>, bounds: CGRect? = nil, contentBounds: CGRect? = nil, limits: CanvasLimits? = nil, fit: CanvasFit? = nil, presets: [CGFloat]? = nil,
        stepFactor: CGFloat? = nil
    ) {
        _viewport = viewport
        self.bounds = bounds
        self.contentBounds = contentBounds
        self.limits = limits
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
                            let target = viewport.transformed(to: scale, anchoredAt: center).constrained(to: (limits ?? inheritedLimits).region(around: contentBounds), in: bounds)
                            Toggle(isOn: Binding(get: { viewport.scale == target.scale }, set: { _ in viewport = target })) { Text(Double(scale), format: .percent.precision(.fractionLength(0...1))) }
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
        let target = action.applying(to: viewport, in: bounds, content: contentBounds, limits: limits ?? inheritedLimits, fit: fit ?? inheritedFit, step: activeStepFactor)
        return Button(controls.title, systemImage: controls.symbol) { viewport = target }.disabled(target == viewport).help(Text(controls.title))
    }

    private var level: Text {
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return Text(Double(viewport.scale), format: format).monospacedDigit()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry var canvasFit = CanvasFit()
    @Entry var canvasLimits = CanvasLimits.content
    @Entry var canvasReservedKeys: Set<KeyEquivalent> = []
    @Entry var canvasReservedModifiers: EventModifiers = []
}
