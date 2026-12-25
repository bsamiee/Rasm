internal import Algorithms
internal import AppKit
internal import CasePaths
public import CoreGraphics
internal import Desktop
public import Effects
internal import Foundation
public import Interface
internal import Pointer
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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
    private let coast: CanvasCoast
    private let horizontal: Edge?
    private let vertical: Edge?
    let duration: TimeInterval

    init?(from viewport: CanvasViewport, velocity: CGVector, region: CGRect?, rubberBand: RubberBand?) {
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

@CasePathable @dynamicMemberLookup private enum CanvasFlight {
    case coast(CanvasInertia)
    case glide(CanvasGlide)

    var duration: TimeInterval {
        switch self {
        case .coast(let coast): coast.duration
        case .glide(let glide): glide.duration
        }
    }

    func viewport(at elapsed: TimeInterval) -> CanvasViewport {
        switch self {
        case .coast(let coast): coast.viewport(at: elapsed)
        case .glide(let glide): glide.viewport(at: elapsed)
        }
    }

    func zoomVelocity(at elapsed: TimeInterval) -> Double {
        switch self {
        case .coast: 0
        case .glide(let glide): glide.zoomVelocity(at: elapsed)
        }
    }
}

@CasePathable @dynamicMemberLookup private enum CanvasMotion {
    case dragging(CanvasDrag)
    case scrolling(CanvasWheelMode, CanvasWheelPolicy)
    case flying(CanvasFlight, since: TimeInterval, applied: CanvasViewport)
}

private struct CanvasRegionContent<Content: View>: View {
    let region: CanvasRegion
    let content: (CanvasRegion) -> Content

    var body: some View { content(region) }
}

private struct CanvasContentLayer<Content: View>: View {
    let live: CanvasViewport
    let projection: CanvasProjection
    let layoutDirection: LayoutDirection
    let content: (CanvasRegion) -> Content

    var body: some View {
        let viewport = projection.displayed(live)
        CanvasPlacementLayout(viewport: viewport) { CanvasRegionContent(region: viewport.region, content: content).environment(\.layoutDirection, layoutDirection) }.environment(
            \.canvasScale, viewport.scale
        ).environment(\.canvasRotation, viewport.rotation).environment(\.canvasProjection, projection).onChange(of: viewport, initial: true) { _, viewport in projection.stand(at: viewport) }
    }
}

public struct InfiniteCanvas<Content: View, Background: View>: View {
    @Binding private var viewport: CanvasViewport
    @GestureState private var touchOwner: CanvasGesture.Source?
    @GestureState private var transformOwner: CanvasGesture.Source?
    @FocusState private var focused: Bool
    @State private var motion: CanvasMotion?
    @State private var interruptedSources: Set<CanvasGesture.Source> = []
    @State private var unsnapped: (position: CanvasViewport, applied: CanvasViewport)?
    @State private var projection = CanvasProjection()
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
    private let fit: CanvasFit
    private let rubberBand: RubberBand?
    private let navigation: CanvasNavigation
    private let shortcuts: CanvasZoomShortcuts
    private let snapping: CanvasSnapping
    private let subject: ((CGPoint) -> CGRect?)?
    private let onSelection: ((CGPoint) -> Void)?
    private let onNavigation: (() -> Void)?
    private let content: (CanvasRegion) -> Content
    private let background: (CanvasViewport) -> Background

    public init(
        viewport: Binding<CanvasViewport>, contentBounds: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil,
        navigation: CanvasNavigation = .standard, shortcuts: CanvasZoomShortcuts = .init(), snapping: CanvasSnapping = .free, subject: ((_ world: CGPoint) -> CGRect?)? = nil,
        onNavigation: (() -> Void)? = nil, onSelection: ((_ world: CGPoint) -> Void)? = nil, @ContentBuilder content: @escaping (CanvasRegion) -> Content,
        @ContentBuilder background: @escaping (CanvasViewport) -> Background
    ) {
        _viewport = viewport
        self.contentBounds = contentBounds
        self.limits = limits
        self.fit = fit
        self.rubberBand = rubberBand
        self.navigation = navigation
        self.shortcuts = shortcuts
        self.snapping = snapping
        self.subject = subject
        self.onSelection = onSelection
        self.onNavigation = onNavigation
        self.content = content
        self.background = background
    }

    private var enabledNavigation: CanvasNavigation { isEnabled ? navigation : [] }

    private var canNavigateWithKeyboard: Bool { enabledNavigation.contains(.keyboard) }

    private var animates: Bool { motionPolicy == .system && !renderActivity.isPaused }

    private var region: CGRect? { limits.region(around: contentBounds) }

    private var liveViewport: CanvasViewport { motion?.dragging.flatMap { drag in drag.origin == viewport.settled ? rendered(drag) : nil } ?? viewport.settled }

    private func worldStep(in position: CanvasViewport) -> CGFloat? { snapping.worldStep(in: position, grid: canvasStyle.grid) }

    private func snapped(_ position: CanvasViewport) -> CanvasViewport { worldStep(in: position).map { position.snapped(to: $0, within: region) } ?? position }

    private func stepped(toward target: CanvasViewport) -> CanvasViewport {
        let reached = worldStep(in: viewport).map { viewport.advanced(toward: target, covering: $0) } ?? target
        return snapped(reached.constrained(to: region)).keepingFit(of: viewport)
    }

    private func rendered(_ drag: CanvasDrag) -> CanvasViewport { drag.source == .transform ? drag.preview : snapped(drag.preview) }

    // --- [PRESENTATION]

    public var body: some View {
        let live = liveViewport
        let actions = CanvasZoomAction.allCases.filter { action in target(for: action) != live }
        let surface = CanvasContentLayer(live: live, projection: projection, layoutDirection: layoutDirection, content: content).environment(\.canvasFit, fit).environment(\.canvasLimits, limits)
            .background {
                Color.clear.overlay { background(live).environment(\.surfaceFrame, projection.frame(of: live)) }.contentShape(.interaction, Rectangle()).pointerDrag(
                    .init(minimumDistance: canvasStyle.panDragMinimumDistance), coordinateSpace: .canvasViewport, isEnabled: enabledNavigation.contains(.pan),
                    shouldBegin: { _ in reservedModifiers.isDisjoint(with: EventModifiers(appKitFlags: NSEvent.modifierFlags)) }, onTransition: receivePointerDrag
                ).gesture(touchPanGesture, isEnabled: enabledNavigation.contains(.pan)).simultaneousGesture(selectionGesture, isEnabled: isEnabled && onSelection != nil)
            }.simultaneousGesture(transformGesture, isEnabled: !enabledNavigation.isDisjoint(with: [.magnify, .rotate])).background {
                TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: motion?.flying == nil || !animates)) { frame in
                    Color.clear.onChange(of: frame.date) { advance(at: CACurrentMediaTime()) }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        let interactive = surface.coordinateSpace(.canvasViewport).environment(\.layoutDirection, .leftToRight).contentShape(Rectangle()).clipped().onRoutedWheel(handleScroll).onSmartMagnify(
            smartZoom
        ).focusable(canNavigateWithKeyboard, interactions: .edit).focused($focused).onKeyPress { handleKey($0) }.commands(LocalizedStringResource("Canvas", bundle: .module)) {
            (focused ? CanvasZoomAction.allCases.filter { action in shortcuts.window[action] != nil } : []).map { action in
                let controls = action.controls
                return Command(
                    controls.id, controls.title, systemImage: controls.symbol, shortcuts: shortcuts.window[action].map { shortcut in [.keyboard(shortcut)] } ?? [], isEnabled: actions.contains(action)
                ) { zoom(action) }
            }
        }
        let accessible = interactive.accessibilityValue(Text(Double(live.scale), format: .percent.precision(.fractionLength(0)))).accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: zoom(.zoomIn)
            case .decrement: zoom(.zoomOut)
            @unknown default: break
            }
        }.accessibilityZoomAction { gesture in zoom(gesture.direction == .zoomIn ? .zoomIn : .zoomOut, at: gesture.point) }.accessibilityScrollAction(turnPage).accessibilityActions {
            ForEach(actions, id: \.self) { action in Button(action.controls.title) { zoom(action) } }
        }
        return accessible.onGeometryChange(for: CGSize.self, of: \.size) { size in resize(to: size) }.onChange(of: displayScale) { resize(to: viewport.viewportSize) }.onChange(of: contentBounds) {
            resize(to: viewport.viewportSize)
        }.onChange(of: fit) { resize(to: viewport.viewportSize) }.onChange(of: limits) { resize(to: viewport.viewportSize) }.onChange(of: viewport.destination, initial: true) { _, destination in
            _ = destination.map { target in motion?.flying?.0.glide?.target == target || fly(to: target.constrained(to: region)) }
        }.onChange(of: touchOwner, endReleasedGesture).onChange(of: transformOwner, endReleasedGesture).onChange(of: animates) { _, animates in (animates ? nil : land)?() }.onChange(
            of: enabledNavigation
        ) { cancelNavigation() }.observeWindow(onEvent: { event, state in
            switch event {
            case .willResignActive, .resignedKey, .willClose, .willMiniaturize, .willBeginSheet: cancelNavigation()
            case .changedOcclusion where state.isOccluded: cancelNavigation()
            default: break
            }
        }).onDisappear(perform: cancelNavigation)
    }

    private func resize(to size: CGSize) { viewport = viewport.resized(to: size, backingScale: displayScale, contentBounds: contentBounds, limits: limits, fit: fit) }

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
            switch value.location.applying(projection.displayed(liveViewport).viewportToWorld) {
            case let point where point.isFinite:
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
        let drag = motion?.dragging
        switch (!enabledNavigation.isEmpty && !interruptedSources.contains(input.source), drag) {
        case (true, let current?) where current.source == input.source && current.origin == viewport: motion = .dragging(tracking(input, from: current))
        case (true, _) where drag == nil || input.source == .transform && drag?.source != .transform:
            let starting = drag.map(rendered) ?? viewport.settled
            interruptedSources.formUnion(drag.map { previous in [previous.source] } ?? [])
            (starting == viewport ? nil : $viewport)?.wrappedValue = starting
            let base = starting.removingRubberBand(rubberBand, within: region)
            focused = canNavigateWithKeyboard
            onNavigation?()
            let initialAnchor = input.anchor.flatMap { $0.isFinite ? $0 : nil }
            let initialWorldAnchor = initialAnchor.map { $0.applying(base.viewportToWorld) }.flatMap { $0.isFinite ? $0 : nil }
            let started = CanvasDrag(source: input.source, origin: starting, base: base, preview: starting, anchor: initialAnchor, worldAnchor: initialWorldAnchor, recentVelocity: nil)
            motion = .dragging(tracking(input, from: started))
        default: break
        }
    }

    private func finish(_ input: CanvasGesture) {
        switch motion?.dragging {
        case let current? where current.source == input.source:
            motion = nil
            switch (viewport, input) {
            case (current.origin, .pan(_, _, let velocity, let time)) where !enabledNavigation.isEmpty:
                let released = effectiveReleaseVelocity(release: velocity, at: time, recent: current.recentVelocity)
                let coast = animates ? CanvasInertia(from: current.preview, velocity: released, region: region, rubberBand: rubberBand) : nil
                let destination = snapped(coast == nil ? current.preview.constrained(to: region) : current.preview)
                motion = coast.map { coast in CanvasMotion.flying(.coast(coast), since: time, applied: destination) }
                viewport = destination
            case (current.origin, .transform) where !enabledNavigation.isEmpty: viewport = projectTransform(input, from: current).constrained(to: region)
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
        switch motion?.dragging {
        case let active? where active.source == source:
            motion = nil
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
        switch (delivery, motion) {
        case (.interrupted, .scrolling):
            motion = nil
            return false
        case (.packet, .dragging), (.interrupted, _): return false
        case (.packet(let sample, _, let anchor, let onset?), _) where enabledNavigation.contains(.wheel):
            let policy = canvasStyle.wheelPolicy
            let mode = CanvasWheelMode(onset, at: anchor, policy: policy)
            let travel = traveled(by: sample, mode: mode, policy: policy)
            switch (mode, travel.moves) {
            case (.pan, true) where navigation.contains(.pan), (.zoom, _) where navigation.contains(.magnify) && sample.hasMotion && sample.delta.dy != 0:
                motion = sample.timing.stage == .impulse ? nil : .scrolling(mode, policy)
                focused = canNavigateWithKeyboard
                onNavigation?()
                unsnapped = (travel.position, travel.applied)
                viewport = travel.applied
                return true
            default: return false
            }
        case (.packet(let sample, _, _, nil), .scrolling(let mode, let policy)):
            let travel = traveled(by: sample, mode: mode, policy: policy)
            switch (sample.timing.stage, mode) {
            case (.gesture(.cancelled), _), (.momentum(.ended), _), (.momentum(.cancelled), _), (.gesture(.ended), .zoom): motion = nil
            default: break
            }
            unsnapped = (travel.position, travel.applied)
            (travel.applied == viewport ? nil : $viewport)?.wrappedValue = travel.applied
            return true
        case (.packet, _): return false
        }
    }

    private func traveled(by sample: WheelEvent, mode: CanvasWheelMode, policy: CanvasWheelPolicy) -> (position: CanvasViewport, applied: CanvasViewport, moves: Bool) {
        let current = viewport.settled
        switch (mode, sample.unit, sample.timing.stage) {
        case (.pan, .lines, .impulse):
            let applied = stepped(toward: mode.applying(sample, to: current, policy: policy))
            return (applied, applied, applied != current)
        case (.pan, _, _):
            let origin = unsnapped.flatMap { $0.applied == current ? $0.position : nil } ?? current
            let position = mode.applying(sample, to: origin, policy: policy).constrained(to: region).keepingFit(of: origin)
            return (position, snapped(position), position != origin)
        case (.zoom, _, _):
            let position = mode.applying(sample, to: current, policy: policy).constrained(to: region)
            return (position, position, position != current)
        }
    }

    // --- [COMMANDS]

    private func handleKey(_ key: KeyPress) -> KeyPress.Result {
        let isDragging = motion?.dragging != nil
        switch (canNavigateWithKeyboard, key.key, shortcuts.action(for: key.key, key.modifiers)) {
        case (true, let pressed, _) where reservedKeys.contains(pressed): return .ignored
        case (true, .escape, _) where motion != nil:
            cancelNavigation()
            return .handled
        case (true, _, let action?) where action.isAvailable(in: navigation) && !isDragging: return zoom(action) ? .handled : .ignored
        case (true, .home, _) where !isDragging:
            let homeTarget = contentBounds.flatMap { viewport.fitted(to: $0, policy: fit) } ?? viewport.centering(on: .zero, scale: 1)
            return navigate(to: homeTarget.constrained(to: region)) ? .handled : .ignored
        case (true, _, _) where navigation.contains(.pan) && !isDragging && key.modifiers.chord.isSubset(of: .shift):
            let multiplier: CGFloat = key.modifiers.contains(.shift) ? 5 : 1
            let line = canvasStyle.wheelPolicy.panPointsPerLine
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
        action.isAvailable(in: enabledNavigation)
            ? action.applying(to: viewport.destination ?? liveViewport, content: contentBounds, limits: limits, fit: fit, step: canvasStyle.zoomStepFactor, anchor: anchor) : liveViewport
    }

    @discardableResult private func zoom(_ action: CanvasZoomAction, at anchor: CGPoint? = nil) -> Bool { announce(fly(to: target(for: action, at: anchor))) }

    private func smartZoom(at anchor: CGPoint) -> Bool {
        let current = liveViewport
        let world = anchor.applying(current.viewportToWorld)
        return enabledNavigation.contains(.magnify) && world.isFinite
            && announce(fly(to: current.magnifying(at: anchor, onto: subject?(world), content: contentBounds, fit: fit, style: canvasStyle).constrained(to: region)))
    }

    @discardableResult private func navigate(to target: CanvasViewport) -> Bool {
        switch !enabledNavigation.isEmpty && target != viewport {
        case true:
            cancelNavigation()
            viewport = target
            return announce(true)
        case false: return false
        }
    }

    private func announce(_ moved: Bool) -> Bool {
        (moved ? onNavigation : nil)?()
        return moved
    }

    // --- [MOTION]

    private func fly(to target: CanvasViewport) -> Bool {
        let now = CACurrentMediaTime()
        let start = liveViewport
        let velocity = motion?.flying.map { flight, since, _ in flight.zoomVelocity(at: max(0, now - since)) } ?? 0
        let glide = animates ? CanvasGlide(from: start, to: target, zoomVelocity: velocity, spring: theme.motion.snappy) : nil
        interruptedSources.formUnion(motion?.dragging.map { drag in [drag.source] } ?? [])
        let departing = glide == nil ? target : start.flying(to: target)
        motion = glide.map { glide in CanvasMotion.flying(.glide(glide), since: now, applied: departing) }
        viewport = departing
        return target != start
    }

    private func advance(at timestamp: TimeInterval) {
        switch motion?.flying {
        case (let flight, let since, let applied)? where animates && applied == viewport:
            let elapsed = max(0, timestamp - since)
            let isSettled = elapsed >= flight.duration
            let position = flight.viewport(at: elapsed)
            let next =
                switch flight {
                case .coast: snapped(isSettled ? position.constrained(to: region) : position)
                case .glide(let glide): isSettled ? position : position.constrained(to: region).flying(to: glide.target)
                }
            motion = isSettled ? nil : CanvasMotion.flying(flight, since: since, applied: next)
            viewport = next
        case .some:
            motion = nil
            _ = viewport.destination.map { target in fly(to: target.constrained(to: region)) }
        case nil: break
        }
    }

    private func land() {
        switch motion?.flying {
        case (_, _, let applied)?:
            motion = nil
            (applied == viewport || viewport.destination != nil ? $viewport : nil)?.wrappedValue = (viewport.destination ?? applied).constrained(to: region)
        case nil: break
        }
    }

    private func cancelNavigation() {
        switch motion.take() {
        case .dragging(let active)?:
            interruptedSources.insert(active.source)
            constrainViewport(replacing: active.origin)
        case .flying(.coast, _, let applied)?: constrainViewport(replacing: applied)
        case .flying(.glide, _, _)?: viewport = viewport.settled
        case .scrolling?, nil: break
        }
    }

    private func constrainViewport(replacing previous: CanvasViewport) {
        let constrained = previous.constrained(to: region)
        (viewport == previous && constrained != previous ? $viewport : nil)?.wrappedValue = constrained
    }
}

extension InfiniteCanvas where Background == CanvasDotGrid {
    public init(
        viewport: Binding<CanvasViewport>, contentBounds: CGRect? = nil, limits: CanvasLimits = .content, fit: CanvasFit = .init(), rubberBand: RubberBand? = nil,
        navigation: CanvasNavigation = .standard, shortcuts: CanvasZoomShortcuts = .init(), snapping: CanvasSnapping = .free, subject: ((_ world: CGPoint) -> CGRect?)? = nil,
        onNavigation: (() -> Void)? = nil, onSelection: ((_ world: CGPoint) -> Void)? = nil, @ContentBuilder content: @escaping (CanvasRegion) -> Content
    ) {
        self.init(
            viewport: viewport, contentBounds: contentBounds, limits: limits, fit: fit, rubberBand: rubberBand, navigation: navigation, shortcuts: shortcuts, snapping: snapping, subject: subject,
            onNavigation: onNavigation, onSelection: onSelection, content: content, background: { viewport in CanvasDotGrid(viewport: viewport) })
    }
}

public struct CanvasDotGrid: View {
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.theme.colors.border) private var border
    private let viewport: CanvasViewport

    public init(viewport: CanvasViewport) { self.viewport = viewport }

    public var body: some View {
        let activePolicy = canvasStyle.grid
        let pattern: FieldEffect.GridPattern = viewport.showsPixelGrid ? .grid : activePolicy.pattern
        let worldStep = activePolicy.worldStep(in: viewport)
        let screenStep = worldStep * viewport.scale
        let radius = min(max(0, activePolicy.diameter), screenStep) / 2
        let ink = activePolicy.color.map { color in AnyShapeStyle(color) } ?? AnyShapeStyle(border)
        let tint = GraphicsContext.Shading.style(ink.opacity(Double(min(max(0, activePolicy.opacity), 1))))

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
        _ pattern: FieldEffect.GridPattern, in graphics: GraphicsContext, visibleWorld: CGRect, worldStep: CGFloat, viewport: CanvasViewport, radius: CGFloat, policy: CanvasGridPolicy,
        tint: GraphicsContext.Shading
    ) {
        let minimumPitch = max(visibleWorld.width, visibleWorld.height) / CGFloat(max(1, policy.maximumVisibleIntervals))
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
            case .dots, .checker: graphics.fill(path, with: tint)
            case .grid, .brick, .hexagon, .triangle: graphics.stroke(path, with: tint, lineWidth: max(0.5, policy.strokeWidth))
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
        let current = viewport.destination ?? viewport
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
                            let target = current.transformed(to: scale, anchoredAt: center).constrained(to: (limits ?? inheritedLimits).region(around: contentBounds), in: bounds)
                            Toggle(isOn: Binding(get: { current.scale == target.scale }, set: { _ in viewport = viewport.flying(to: target) })) {
                                Text(Double(scale), format: .percent.precision(.fractionLength(0...1)))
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
        let current = viewport.destination ?? viewport
        let target = action.applying(to: current, in: bounds, content: contentBounds, limits: limits ?? inheritedLimits, fit: fit ?? inheritedFit, step: activeStepFactor)
        return Button(controls.title, systemImage: controls.symbol) { viewport = viewport.flying(to: target) }.disabled(target == current)
    }

    private var level: Text {
        let format: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
        return Text(Double(viewport.scale), format: format).monospacedDigit()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MetalSurfaceConfiguration {
    public static let canvasBackground = Self().with { settings in
        settings.contentsGravity = .topLeft
        settings.emptyFrame = .clear
        settings.presentsWithTransaction = true
    }
}

extension EnvironmentValues {
    @Entry var canvasFit = CanvasFit()
    @Entry var canvasLimits = CanvasLimits.content
    @Entry var canvasReservedKeys: Set<KeyEquivalent> = []
    @Entry var canvasReservedModifiers: EventModifiers = []
}
