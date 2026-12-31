internal import AppKit
internal import CasePaths
public import CoreGraphics
public import Effects
internal import Foundation
public import Interface
internal import QuartzCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct InfiniteCanvas<Content: View, Background: View>: View {
    @Binding private var viewport: CanvasViewport

    @GestureState private var touchOwner: CanvasGesture.Source?
    @GestureState private var transformOwner: CanvasGesture.Source?

    @FocusState private var ownFocus: CanvasFocus?

    @State private var ownProjection = CanvasProjection()
    @State private var motion: CanvasMotion?
    @State private var displaced: Set<CanvasGesture.Source> = []

    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.canvasNavigation) private var allowed
    @Environment(\.theme.motion.snappy) private var spring
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection

    private var host: CanvasHost?
    private let extent: CanvasExtent
    private let navigation: CanvasNavigation
    private let shortcuts: CanvasZoomShortcuts
    private let snapping: CanvasSnapping
    private let subject: ((CGPoint) -> CGRect?)?
    private let onSelection: ((CGPoint) -> Void)?
    private let onNavigation: (() -> Void)?
    private let onResize: ((CGSize, CGFloat) -> Void)?
    private let content: (CanvasRegion) -> Content
    private let background: (CanvasViewport) -> Background

    public init(
        viewport: Binding<CanvasViewport>, within extent: CanvasExtent = CanvasExtent(), navigation: CanvasNavigation = .standard, shortcuts: CanvasZoomShortcuts = .init(),
        snapping: CanvasSnapping = .free, subject: ((_ world: CGPoint) -> CGRect?)? = nil, onNavigation: (() -> Void)? = nil, onSelection: ((_ world: CGPoint) -> Void)? = nil,
        onResize: ((_ size: CGSize, _ backingScale: CGFloat) -> Void)? = nil, @ContentBuilder content: @escaping (CanvasRegion) -> Content,
        @ContentBuilder background: @escaping (CanvasViewport) -> Background = { CanvasGrid(viewport: $0) }
    ) {
        _viewport = viewport
        self.extent = extent
        self.navigation = navigation
        self.shortcuts = shortcuts
        self.snapping = snapping
        self.subject = subject
        self.onSelection = onSelection
        self.onNavigation = onNavigation
        self.onResize = onResize
        self.content = content
        self.background = background
    }

    private var focus: FocusState<CanvasFocus?>.Binding { host?.focus ?? $ownFocus }
    private var projection: CanvasProjection { host?.projection ?? ownProjection }
    private var enabledNavigation: CanvasNavigation { isEnabled ? navigation.intersection(allowed) : [] }
    private var keyTarget: CanvasFocus? { enabledNavigation.contains(.keyboard) ? .canvas : nil }
    private var ownsKeyboard: Bool { keyTarget != nil && focus.wrappedValue == .canvas && !NSTextInputContext.isComposing }
    private var animates: Bool { motionPolicy == .system && !renderActivity.isPaused }

    private var navigator: CanvasNavigator {
        CanvasNavigator(
            viewport: viewport, motion: motion, displaced: displaced, time: CACurrentMediaTime(), extent: extent, navigation: enabledNavigation, snapping: snapping, style: canvasStyle,
            spring: animates ? spring : nil)
    }

    // --- [PRESENTATION]

    public var body: some View {
        let current = navigator
        let live = current.live
        let available = CanvasZoomAction.allCases.filter { action in current.target(for: action) != nil }
        let surface = CanvasContentLayer(live: live, projection: projection, layoutDirection: layoutDirection, content: content).environment(\.canvasExtent, extent).background {
            exposed(live, offering: available)
        }.simultaneousGesture(transformGesture, isEnabled: !enabledNavigation.isDisjoint(with: [.magnify, .rotate])).background {
            TimelineView(.animation(minimumInterval: renderActivity.frameInterval, paused: motion?.flying == nil || !animates)) { frame in
                Color.clear.onChange(of: frame.date) { take(navigator.advancing) }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
        let interactive = surface.coordinateSpace(.canvasViewport).environment(\.layoutDirection, .leftToRight).contentShape(Rectangle()).clipped().onRoutedWheel(scroll).onSmartMagnify(smartZoom)
            .accessibilityZoomAction { gesture in take(navigator.zooming(gesture.direction == .zoomIn ? .zoomIn : .zoomOut, at: gesture.point), reporting: onNavigation) }.accessibilityScrollAction {
                edge in take(navigator.panning(toward: edge, by: viewport.viewportSize), reporting: onNavigation)
            }.commands(LocalizedStringResource("Canvas", bundle: .module)) {
                (ownsKeyboard ? CanvasZoomAction.allCases : []).compactMap { action in
                    shortcuts.window[action].map { shortcut in
                        let controls = action.controls
                        return Command(controls.id, controls.title, systemImage: controls.symbol, shortcuts: [.keyboard(shortcut)], isEnabled: available.contains(action)) {
                            take(navigator.zooming(action), reporting: onNavigation)
                        }
                    }
                }
            }
        return interactive.environment(\.canvasNavigation, enabledNavigation).onGeometryChange(for: CGSize.self, of: \.size) { size in resize(to: size) }.onChange(of: displayScale) {
            resize(to: viewport.viewportSize)
        }.onChange(of: extent) { resize(to: viewport.viewportSize) }.onChange(of: viewport, initial: true) { take(navigator.reconciled) }.onChange(of: touchOwner, release).onChange(
            of: transformOwner, release
        ).onChange(of: animates) { take(animates ? nil : navigator.landing) }.onChange(of: enabledNavigation) { take(navigator.cancelled) }.observeWindow(onEvent: { event, state in
            let interrupts =
                switch event {
                case .willResignActive, .resignedKey, .willClose, .willMiniaturize, .willBeginSheet: true
                case .changedOcclusion: state.isOccluded
                default: false
                }
            take(interrupts ? navigator.cancelled : nil)
        }).onDisappear { take(navigator.cancelled) }
    }

    func hosted(by host: CanvasHost) -> Self {
        var hosted = self
        hosted.host = host
        return hosted
    }

    private func exposed(_ live: CanvasViewport, offering available: [CanvasZoomAction]) -> some View {
        let focused = Color.clear.focusable(keyTarget != nil, interactions: .edit).focused(focus, equals: .canvas).onKeyPress { press in handleKey(press) }
        let drawn = spoken(focused, at: live.scale, offering: available).overlay { background(live).environment(\.surfaceFrame, projection.frame(of: live)) }
        let pans = enabledNavigation.contains(.pan)
        let configuration = Drag.Configuration(minimumDistance: canvasStyle.panDragMinimumDistance)
        let dragged = drawn.contentShape(.interaction, Rectangle()).pointerDrag(configuration, coordinateSpace: .canvasViewport, isEnabled: pans, shouldBegin: admits, onTransition: receive)
        return dragged.gesture(touchPanGesture, isEnabled: pans).simultaneousGesture(selectionGesture, isEnabled: isEnabled && (keyTarget != nil || onSelection != nil))
    }

    private func spoken(_ canvas: some View, at scale: CGFloat, offering available: [CanvasZoomAction]) -> some View {
        let level = Text(Double(scale), format: .percent.precision(.fractionLength(0)))
        let labeled = canvas.accessibilityElement(children: .ignore).accessibilityLabel(Text("Canvas", bundle: .module)).accessibilityValue(level)
        return labeled.accessibilityAdjustableAction { direction in
            let action: CanvasZoomAction? =
                switch direction {
                case .increment: .zoomIn
                case .decrement: .zoomOut
                @unknown default: nil
                }
            take(navigator.zooming(action), reporting: onNavigation)
        }.accessibilityActions { ForEach(available, id: \.self) { action in Button(action.controls.title) { take(navigator.zooming(action), reporting: onNavigation) } } }
    }

    private func admits(_ contact: Contact) -> Bool { host?.reservedModifiers.isDisjoint(with: contact.modifiers) != false }
    private func resize(to size: CGSize) { onResize?(size, displayScale) ?? $viewport.commit(viewport.resized(to: size, backingScale: displayScale, within: extent)) }

    @discardableResult private func take(_ next: CanvasNavigator?, reporting report: (() -> Void)? = nil) -> Bool {
        switch next {
        case let next?:
            (motion, displaced) = (next.motion, next.displaced)
            $viewport.commit(next.viewport)
            report?()
            return true
        case nil: return false
        }
    }

    // --- [GESTURES]

    private var touchPanGesture: some Gesture {
        gesture(DragGesture(minimumDistance: canvasStyle.panDragMinimumDistance, coordinateSpace: .canvasViewport, inputKinds: .directTouch), ownership: $touchOwner, source: .touch) { value in
            .pan(.touch, value.translation, CGVector(dx: value.velocity.width, dy: value.velocity.height), CACurrentMediaTime())
        }
    }

    private var transformGesture: some Gesture {
        let input: AnyGesture<CanvasGesture> =
            switch (enabledNavigation.contains(.magnify), enabledNavigation.contains(.rotate)) {
            case (true, false): AnyGesture(MagnifyGesture().map { .transform($0.magnification, nil, $0.startLocation) })
            case (false, _): AnyGesture(RotateGesture().map { .transform(nil, $0.rotation, $0.startLocation) })
            case (true, true):
                AnyGesture(
                    MagnifyGesture().simultaneously(with: RotateGesture()).map { value in
                        .transform(value.first?.magnification, value.second?.rotation, value.first?.startLocation ?? value.second?.startLocation)
                    })
            }
        return gesture(input, ownership: $transformOwner, source: .transform) { $0 }
    }

    private var selectionGesture: some Gesture {
        SpatialTapGesture(coordinateSpace: .canvasViewport, inputKinds: [.pointer, .directTouch]).onEnded { value in
            focus.wrappedValue = keyTarget
            onSelection?(value.location.applying(projection.displayed(navigator.live).viewportToWorld))
        }
    }

    private func gesture<Value: Gesture>(
        _ gesture: Value, ownership: GestureState<CanvasGesture.Source?>, source: CanvasGesture.Source, project: @escaping (Value.Value) -> CanvasGesture
    ) -> some Gesture where Value.Value: Equatable {
        gesture.updating(ownership) { _, owner, transaction in
            transaction.disablesAnimations = true
            owner = source
        }.onChanged { value in track(project(value)) }.onEnded { value in take(navigator.finishing(project(value))) }
    }

    private func receive(_ transition: Drag.Transition) {
        let input = transition.sample.map { sample in CanvasGesture.pan(.pointer, sample.translation, sample.velocity, CACurrentMediaTime()) }
        switch (transition.phase, input) {
        case (.active, let input?): track(input)
        case (.ended, let input?): take((navigator.finishing(input) ?? navigator).ending(.pointer))
        case (.active, nil), (.idle, _), (.pending, _), (.ended, nil), (.cancelled, _): take(navigator.ending(.pointer))
        }
    }

    private func track(_ input: CanvasGesture) {
        let current = navigator
        switch current.beginning(input, displayed: projection.displayed(current.live)) {
        case let begun?:
            focus.wrappedValue = input.source == .transform ? focus.wrappedValue : keyTarget
            take(begun, reporting: onNavigation)
        case nil: take(current.tracking(input))
        }
    }

    private func release(_ previous: CanvasGesture.Source?, _ owner: CanvasGesture.Source?) { take(owner == nil ? previous.map { source in navigator.ending(source) } : nil) }

    // --- [COMMANDS]

    private func scroll(_ delivery: WheelDelivery) -> Bool {
        switch delivery {
        case .packet(let sample, _, let anchor, let onset?): return take(navigator.scrolling(sample, from: onset, at: anchor), reporting: onNavigation)
        case .packet(let sample, _, _, nil): return take(navigator.scrolling(sample))
        case .interrupted:
            take(navigator.releasingWheel)
            return false
        }
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        let owns = ownsKeyboard && host?.reservedKeys.contains(press.key) != true
        let held = press.heldModifiers
        let edge = held.isSubset(of: .shift) ? press.key.edge(in: .leftToRight) : nil
        let handled: Bool =
            switch shortcuts.action(for: press.key, press.modifiers) {
            case _ where !owns: false
            case _ where press.key == .escape && held.isEmpty: take(navigator.interrupted)
            case _ where motion?.dragging != nil: false
            case let action?: take(navigator.zooming(action), reporting: onNavigation)
            case nil where press.key == .home && held.isEmpty: take(navigator.homing, reporting: onNavigation)
            case nil:
                take(
                    edge.flatMap { navigator.panning(toward: $0, by: canvasStyle.wheelPolicy.panPointsPerLine, multiplier: held.contains(.shift) ? canvasStyle.shiftPanMultiplier : 1) },
                    reporting: onNavigation)
            }
        return handled ? .handled : .ignored
    }

    private func smartZoom(at anchor: CGPoint) -> Bool {
        let current = navigator
        let world = anchor.applying(projection.displayed(current.live).viewportToWorld)
        return take(current.magnifying(at: anchor, onto: subject?(world)), reporting: onNavigation)
    }
}

enum CanvasFocus: Hashable { case canvas }

struct CanvasHost {
    let projection: CanvasProjection
    let focus: FocusState<CanvasFocus?>.Binding
    let reservedKeys: Set<KeyEquivalent>
    let reservedModifiers: EventModifiers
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MetalSurfaceConfiguration { public static let canvasBackground = Self(presentsWithTransaction: true, contentsGravity: .topLeft, emptyFrame: .clear) }
