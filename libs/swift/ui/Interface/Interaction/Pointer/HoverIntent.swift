public import AppKit
public import CoreGraphics
internal import Desktop
public import Foundation
internal import Pointer
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct HoverDwell: Equatable, Hashable, Sendable {
    public static let immediate = Self(enterDelay: .zero, exitDelay: .zero)
    public static let asymmetric = Self(enterDelay: .milliseconds(90), exitDelay: .milliseconds(220))

    public let enterDelay: Duration
    public let exitDelay: Duration

    public init(enterDelay: Duration = .zero, exitDelay: Duration = .zero) {
        self.enterDelay = max(.zero, enterDelay)
        self.exitDelay = max(.zero, exitDelay)
    }
}

public struct HoverIntentState: Equatable, Sendable {
    // --- [TYPES]

    public enum Event: Equatable, Sendable {
        case pointerChanged(inside: Bool)
        case eligibilityChanged(allowed: Bool)
        case dwellCompleted(target: Bool)
        case disappeared
    }

    public struct Step: Equatable, Sendable {
        public let engagementChanged: Bool?
        public let scheduleDelay: Duration?
        public let state: HoverIntentState
    }

    private enum Engagement: Equatable, Sendable { case idle, entering, engaged, exiting }

    // --- [STATE]

    public private(set) var isInside = false
    public private(set) var isAllowed: Bool
    private var engagement: Engagement = .idle

    public var isEngaged: Bool { engagement == .engaged || engagement == .exiting }

    public var pendingTarget: Bool? {
        switch engagement {
        case .entering: true
        case .exiting: false
        case .idle, .engaged: nil
        }
    }

    public init(isAllowed: Bool = true) { self.isAllowed = isAllowed }

    // --- [TRANSITIONS]

    private init(isInside: Bool, isAllowed: Bool, engagement: Engagement) {
        self.isInside = isInside
        self.isAllowed = isAllowed
        self.engagement = engagement
    }

    public func next(on event: Event, dwell: HoverDwell) -> Step {
        switch event {
        case .pointerChanged(let inside): next(inside: inside, allowed: isAllowed, dwell: dwell)
        case .eligibilityChanged(let allowed): next(inside: isInside, allowed: allowed, dwell: dwell)
        case .dwellCompleted(let target) where target == pendingTarget: step(inside: isInside, allowed: isAllowed, engagement: target ? .engaged : .idle, dwell: dwell)
        case .dwellCompleted: step(inside: isInside, allowed: isAllowed, engagement: engagement, dwell: dwell)
        case .disappeared: step(inside: false, allowed: isAllowed, engagement: .idle, dwell: dwell)
        }
    }

    fileprivate func next(inside: Bool, allowed: Bool, dwell: HoverDwell) -> Step {
        let delay = inside ? dwell.enterDelay : dwell.exitDelay
        let engagement: Engagement =
            switch (allowed, inside, isEngaged, delay) {
            case (false, _, _, _), (_, false, false, _), (_, false, true, .zero): .idle
            case (_, true, true, _), (_, true, false, .zero): .engaged
            case (_, true, false, _): .entering
            case (_, false, true, _): .exiting
            }
        return step(inside: inside, allowed: allowed, engagement: engagement, dwell: dwell)
    }

    private func step(inside: Bool, allowed: Bool, engagement: Engagement, dwell: HoverDwell) -> Step {
        let next = Self(isInside: inside, isAllowed: allowed, engagement: engagement)
        let deadline = next.pendingTarget.map { $0 ? dwell.enterDelay : dwell.exitDelay }
        return Step(engagementChanged: next.isEngaged != isEngaged ? next.isEngaged : nil, scheduleDelay: deadline, state: next)
    }
}

public struct RestFilter: Equatable, Sendable {
    public private(set) var threshold: CGFloat
    public private(set) var origin: CGPoint?

    public var isSuppressed: Bool { origin != nil }

    public init(threshold: CGFloat = 2) { self.init(threshold: threshold, origin: nil) }

    private init(threshold: CGFloat, origin: CGPoint?) {
        self.threshold = threshold.isFinite ? max(0, threshold) : 2
        self.origin = origin
    }

    public func evaluating(_ point: CGPoint) -> (accepted: Bool, next: Self) {
        switch (point.isFinite, origin) {
        case (false, _): (false, self)
        case (true, nil): (true, self)
        case (true, let origin?) where hypot(point.x - origin.x, point.y - origin.y) > threshold: (true, Self(threshold: threshold))
        case (true, .some): (false, self)
        }
    }

    public mutating func suppress(at point: CGPoint) { self = suppressing(at: point) }

    fileprivate func suppressing(at point: CGPoint) -> Self { Self(threshold: threshold, origin: point.isFinite ? point : origin) }

    public mutating func accepts(_ point: CGPoint) -> Bool {
        let (accepted, next) = evaluating(point)
        self = next
        return accepted
    }

    public mutating func reset() { origin = nil }

    fileprivate mutating func updateThreshold(_ value: CGFloat) { self = Self(threshold: value, origin: origin) }
}

public struct TrackingHoverSample: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case entered(CGPoint)
        case moved(CGPoint)
        case exited
    }

    public let phase: Phase
    public let modifiers: EventModifiers

    public init(phase: Phase, modifiers: EventModifiers = []) {
        self.phase = phase
        self.modifiers = modifiers
    }

    public var location: CGPoint? {
        switch phase {
        case .entered(let point), .moved(let point): point
        case .exited: nil
        }
    }

    public var isInside: Bool {
        switch phase {
        case .entered, .moved: true
        case .exited: false
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class TrackingHoverView: NSView {
    // --- [STATE]

    public var isTrackingEnabled = true {
        didSet {
            switch (oldValue, isTrackingEnabled) {
            case (true, false): suspendTracking()
            case (false, true): refreshTrackingArea()
            case (true, true), (false, false): break
            }
        }
    }

    public var options: NSTrackingArea.Options {
        didSet {
            options = options.hoverTracking
            switch options == oldValue ? nil : options {
            case .some: refreshTrackingArea()
            case nil: break
            }
        }
    }

    public var onHover: (@MainActor (TrackingHoverSample) -> Void)?
    public var isInside: Bool { trackingLocation != nil }
    public var trackingPath: Path? {
        didSet {
            switch (trackingPath, oldValue) {
            case (let current, let previous) where current != previous: scheduleReconciliation()
            default: break
            }
        }
    }

    private var trackingLocation: CGPoint?
    private var activeArea: NSTrackingArea?
    private var observation: WindowObservation?
    private var mouseMoves: MouseMoveDelivery?
    private var reconciliation: Task<Void, Never>?

    public init(frame: NSRect = .zero, options: NSTrackingArea.Options = [.activeAlways, .inVisibleRect], onHover: (@MainActor (TrackingHoverSample) -> Void)? = nil) {
        self.options = options.hoverTracking
        self.onHover = onHover
        super.init(frame: frame)
        setAccessibilityElement(false)
    }

    @available(*, unavailable) public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        reconciliation?.cancel()
        clearTrackingArea()
    }

    // --- [GEOMETRY]

    public override var isFlipped: Bool { true }

    public override func hitTest(_: NSPoint) -> NSView? { nil }

    private func tracks(_ point: CGPoint) -> Bool { (options.contains(.inVisibleRect) ? visibleRect : bounds).contains(point) && (trackingPath?.contains(point) ?? true) }

    // --- [LIFECYCLE]

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        switch (observation, activeArea) {
        case (.some, _) where newWindow !== (unsafe window), (_, .some) where newWindow !== (unsafe window):
            observation = nil
            suspendTracking()
        default: break
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observation = (unsafe window).map { window in
            WindowObservation(for: window) { [weak self] event, state in
                switch event {
                case .willClose: self?.resetTracking()
                case .willMiniaturize: self?.suspendTracking()
                case .deminiaturized: self?.refreshTrackingArea()
                case .changedOcclusion where state.isOccluded: self?.emitExitIfNeeded()
                case .resignedKey where self?.options.contains(.activeInKeyWindow) == true: self?.emitExitIfNeeded()
                case .willResignActive where self?.options.contains(.activeInActiveApp) == true: self?.emitExitIfNeeded()
                case .changedOcclusion, .becameKey, .resignedKey, .applicationActivated, .applicationDeactivated, .moved, .resized, .changedScreen, .screenParametersChanged, .activeSpaceChanged:
                    self?.scheduleReconciliation()
                default: break
                }
            }
        }
        refreshTrackingArea()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        suspendTracking()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshTrackingArea()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea()
    }

    private func clearTrackingArea() {
        switch activeArea.take() {
        case let area?: removeTrackingArea(area)
        case nil: break
        }
    }

    private func suspendTracking() {
        reconciliation.take()?.cancel()
        clearTrackingArea()
        mouseMoves = nil
        emitExitIfNeeded()
    }

    private func refreshTrackingArea() {
        switch (observation != nil && isTrackingEnabled && !isHiddenOrHasHiddenAncestor, unsafe window) {
        case (true, let window?) where !window.isMiniaturized:
            mouseMoves = mouseMoves ?? MouseMoveDelivery.acquire(for: window)
            let rect = options.contains(.inVisibleRect) ? .zero : bounds
            switch activeArea {
            case let current? where current.options == options && (options.contains(.inVisibleRect) || current.rect == rect): break
            default:
                clearTrackingArea()
                let area = NSTrackingArea(rect: rect, options: options, owner: self, userInfo: nil)
                addTrackingArea(area)
                activeArea = area
            }
            scheduleReconciliation()
        default: suspendTracking()
        }
    }

    // --- [EVENTS]

    public override func mouseEntered(with event: NSEvent) {
        switch (activeArea, event.type == .mouseEntered ? event.trackingArea : nil) {
        case (let current?, let area?) where current === area: mouseMoved(with: event)
        case (.some, nil): mouseMoved(with: event)
        default: break
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        switch (activeArea, unsafe window) {
        case (.some, let attached?) where event.window === attached && !isHiddenOrHasHiddenAncestor:
            let point = convert(event.locationInWindow, from: nil)
            let modifiers = EventModifiers(appKitFlags: event.modifierFlags)
            tracks(point) ? emitMovement(at: point, modifiers: modifiers) : emitExitIfNeeded(modifiers: modifiers)
        default: break
        }
    }

    public override func mouseExited(with event: NSEvent) {
        switch (event.window === (unsafe window), event.type == .mouseExited ? event.trackingArea : nil) {
        case (true, let area) where area == nil || area === activeArea: emitExitIfNeeded(modifiers: EventModifiers(appKitFlags: event.modifierFlags))
        default: break
        }
    }

    fileprivate func synchronizePointer() -> CGPoint? {
        let pointer = NSEvent.mouseLocation
        trackingLocation = (unsafe window).flatMap { hoverLocation(at: pointer, in: $0) }
        return trackingLocation
    }

    fileprivate func synchronizePointer(with event: NSEvent) -> CGPoint? {
        trackingLocation = event.window.flatMap { window in
            window === (unsafe self.window) && event.locationInWindow.isFinite ? hoverLocation(at: window.convertPoint(toScreen: event.locationInWindow), in: window) : nil
        }
        return trackingLocation
    }

    private func scheduleReconciliation() {
        reconciliation =
            reconciliation
            ?? Task { @MainActor [weak self] in
                switch self {
                case let view? where !Task.isCancelled:
                    view.reconciliation = nil
                    switch unsafe view.window {
                    case let window?: view.reconcilePointer(in: window)
                    case nil: break
                    }
                default: break
                }
            }
    }

    private func hoverLocation(at pointer: CGPoint, in window: NSWindow) -> CGPoint? {
        let active =
            switch options.intersection([.activeAlways, .activeInKeyWindow, .activeInActiveApp, .activeWhenFirstResponder]) {
            case .activeInKeyWindow: window.isKeyWindow
            case .activeInActiveApp: NSApp.isActive
            case .activeWhenFirstResponder: window.firstResponder === self
            default: true
            }
        let location = convert(window.convertPoint(fromScreen: pointer), from: nil)
        let eligible = activeArea != nil && active && isTrackingEnabled && !isHiddenOrHasHiddenAncestor && !window.isMiniaturized && window.isVisible && window.isOnActiveSpace && tracks(location)
        return eligible && NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: 0) == window.windowNumber ? location : nil
    }

    private func reconcilePointer(in window: NSWindow) {
        let modifiers = EventModifiers(appKitFlags: NSEvent.modifierFlags)
        switch hoverLocation(at: NSEvent.mouseLocation, in: window) {
        case let point? where trackingLocation != point: emitMovement(at: point, modifiers: modifiers)
        case nil: emitExitIfNeeded(modifiers: modifiers)
        case .some: break
        }
    }

    private func emitMovement(at point: CGPoint, modifiers: EventModifiers) {
        let phase: TrackingHoverSample.Phase = isInside ? .moved(point) : .entered(point)
        trackingLocation = point
        onHover?(TrackingHoverSample(phase: phase, modifiers: modifiers))
    }

    public func resetTracking() {
        suspendTracking()
        onHover = nil
        observation = nil
    }

    private func emitExitIfNeeded(modifiers: EventModifiers = []) {
        switch trackingLocation.take() {
        case .some: onHover?(TrackingHoverSample(phase: .exited, modifiers: modifiers))
        case nil: break
        }
    }
}

@MainActor final class MouseMoveDelivery {
    private static let active = NSMapTable<NSWindow, MouseMoveDelivery>.weakToWeakObjects()
    private weak var window: NSWindow?
    private let originallyEnabled: Bool

    static func acquire(for window: NSWindow) -> MouseMoveDelivery {
        active.object(forKey: window)
            ?? {
                let delivery = MouseMoveDelivery(window: window)
                active.setObject(delivery, forKey: window)
                return delivery
            }()
    }

    private init(window: NSWindow) {
        self.window = window
        originallyEnabled = window.acceptsMouseMovedEvents
        window.acceptsMouseMovedEvents = true
    }

    isolated deinit { window?.acceptsMouseMovedEvents = originallyEnabled }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSTrackingArea.Options {
    fileprivate var hoverTracking: Self {
        let activities: [Self] = [.activeAlways, .activeInKeyWindow, .activeInActiveApp, .activeWhenFirstResponder]
        return subtracting(Self(activities)).union([.mouseEnteredAndExited, .mouseMoved, activities.first(where: contains) ?? .activeAlways])
    }
}

extension EnvironmentValues { @Entry public var suppressesPointerHover = false }

extension View {
    @ContentBuilder public func onHoverIntent(
        in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate, coordinateSpace: some CoordinateSpaceProtocol = .local, onSample: (@MainActor (PointerSample) -> Void)? = nil,
        _ action: @escaping @MainActor (Bool) -> Void
    ) -> some View {
        let tracking = modifier(PointerHoverModifier(coordinateSpace: coordinateSpace, dwell: dwell, shape: shape, engagementChanged: action, perform: onSample))
        switch onSample {
        case nil: tracking
        case .some: tracking.windowFocusScope()
        }
    }

    public func onPointerSample(
        coordinateSpace: some CoordinateSpaceProtocol = .local, channel: SurfaceInteractionChannel? = nil, perform: @escaping @MainActor (PointerSample) -> Void = { _ in }
    ) -> some View { modifier(PointerHoverModifier(coordinateSpace: coordinateSpace, dwell: .immediate, shape: Rectangle(), explicitChannel: channel, perform: perform)).windowFocusScope() }

    public func suppressesPointerHover(_ suppressed: Bool = true) -> some View { transformEnvironment(\.suppressesPointerHover) { inherited in inherited = inherited || suppressed } }

    public func onRestFilteredHover(
        threshold: CGFloat = 2, coordinateSpace: some CoordinateSpaceProtocol = .local, suppress: Bool = false, perform: @escaping @MainActor (HoverPhase) -> Void
    ) -> some View { modifier(PointerHoverModifier(coordinateSpace: coordinateSpace, dwell: .immediate, shape: Rectangle(), rest: (threshold, suppress, perform))) }

    public func onTrackingHover(isEnabled: Bool = true, options: NSTrackingArea.Options = [.activeAlways, .inVisibleRect], perform: @escaping @MainActor (TrackingHoverSample) -> Void) -> some View {
        overlay { TrackingHoverRepresentable(isEnabled: isEnabled, options: options, perform: perform).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct PointerHoverModifier<Space: CoordinateSpaceProtocol, Outline: Shape>: ViewModifier {
    private struct PendingSchedule: Equatable {
        let generation: UInt64
        let target: Bool
        let delay: Duration
    }

    private struct PointerGesture: NSGestureRecognizerRepresentable {
        @MainActor final class Recognizer: NSGestureRecognizer {
            var position: (view: TrackingHoverView, point: CGPoint)?
            var beginPress: (@MainActor (NSEvent) -> Bool)?
            var movePress: (@MainActor (NSEvent) -> Void)?
            var endPress: (@MainActor () -> Void)?
            private var observation: WindowObservation?

            override func location(in view: NSView?) -> NSPoint { position.map { $0.view.convert($0.point, to: view) } ?? super.location(in: view) }

            override func canPrevent(_: NSGestureRecognizer) -> Bool { false }

            override func canBePrevented(by _: NSGestureRecognizer) -> Bool { false }

            override func mouseDown(with event: NSEvent) {
                super.mouseDown(with: event)
                switch (event.window, beginPress?(event)) {
                case (let window?, true?):
                    observation = WindowObservation(for: window, onInterruption: { [weak self] _ in self?.finish(.cancelled) })
                    state = .began
                default: state = .failed
                }
            }

            override func mouseDragged(with event: NSEvent) {
                super.mouseDragged(with: event)
                switch state {
                case .began: movePress?(event)
                default: break
                }
            }

            override func mouseUp(with event: NSEvent) {
                super.mouseUp(with: event)
                finish(.ended)
            }

            override func mouseCancelled(with event: NSEvent) {
                super.mouseCancelled(with: event)
                finish(.cancelled)
            }

            override func reset() {
                super.reset()
                observation = nil
                endPress?()
            }

            private func finish(_ outcome: NSGestureRecognizer.State) {
                switch state {
                case .began:
                    observation = nil
                    state = outcome
                    endPress?()
                default: break
                }
            }
        }

        let space: Space
        let tracker: Tracker
        let refresh: @MainActor () -> Void
        let beginPress: (@MainActor (NSEvent) -> Bool)?
        let movePress: @MainActor (NSEvent) -> Void
        let endPress: @MainActor () -> Void

        func makeNSGestureRecognizer(context: Context) -> Recognizer {
            let recognizer = Recognizer(target: nil, action: nil)
            recognizer.allowedTouchTypes = []
            recognizer.isCancellableByScrollGesture = true
            updateNSGestureRecognizer(recognizer, context: context)
            switch space.coordinateSpace {
            case .local: break
            default: Task { @MainActor in refresh() }
            }
            return recognizer
        }

        func updateNSGestureRecognizer(_ recognizer: Recognizer, context: Context) {
            recognizer.beginPress = beginPress
            recognizer.movePress = movePress
            recognizer.endPress = endPress
            recognizer.isEnabled = beginPress != nil
            let converter = context.converter
            tracker.project = { [space, weak recognizer] view, point in
                recognizer.map { recognizer in
                    recognizer.position = (view, point)
                    defer { recognizer.position = nil }
                    return converter.location(in: space)
                }
            }
        }
    }

    @MainActor private final class Tracker {
        var machine = HoverIntentState()
        var generation: UInt64 = 0
        weak var trackingView: TrackingHoverView?
        var project: (@MainActor (TrackingHoverView, CGPoint) -> CGPoint?)?
        var velocityFilter = PointerVelocityFilter()
        var lastLocation: CGPoint?
        var isPressed = false
        var restFilter = RestFilter()
        var bounds: CGRect = .zero { didSet { updateContribution() } }
        private var restLocation: CGPoint?
        private weak var activeChannel: SurfaceInteractionChannel?
        private var latestSample: PointerSample?
        private let source = UUID()

        isolated deinit { activeChannel?.update(nil, from: source) }

        func sample(channel: SurfaceInteractionChannel?, input: FocusModalityTracker.PointerInput, perform: @MainActor (PointerSample) -> Void) {
            switch lastLocation ?? (isPressed ? latestSample?.location : nil) {
            case let location?:
                switch activeChannel {
                case let previous? where previous !== channel: previous.update(nil, from: source)
                default: break
                }
                activeChannel = channel
                let sample = PointerSample(location: location, velocity: velocityFilter.velocity, modifiers: input.modifiers, pressedButtons: input.buttons, isInside: lastLocation != nil)
                let previous = latestSample
                latestSample = sample
                updateContribution()
                switch previous {
                case let previous? where previous == sample: break
                default: perform(sample)
                }
            case nil: break
            }
        }

        private func updateContribution() {
            activeChannel?.update(latestSample?.surfaceInteraction(in: bounds.size, at: bounds.origin, phase: isPressed ? .pressed : lastLocation != nil ? .hovered : .idle), from: source)
        }

        func endSamples(perform: @MainActor (PointerSample) -> Void) {
            activeChannel?.update(nil, from: source)
            activeChannel = nil
            velocityFilter.reset()
            switch latestSample.take() {
            case let sample?: perform(PointerSample(location: sample.location, modifiers: sample.modifiers))
            case nil: break
            }
        }

        func filter(_ location: CGPoint, suppress: Bool, perform: @MainActor (HoverPhase) -> Void) {
            let pointer = NSEvent.mouseLocation
            let evaluation = suppress ? (accepted: false, next: restFilter.suppressing(at: pointer)) : restFilter.evaluating(pointer)
            restFilter = evaluation.next
            let previous = restLocation
            restLocation = suppress ? nil : evaluation.accepted ? location : previous
            switch (previous, restLocation) {
            case (.some, nil): perform(.ended)
            case (_, let current?) where evaluation.accepted: perform(.active(current))
            default: break
            }
        }

        func endRest(perform: @MainActor (HoverPhase) -> Void) {
            switch restLocation.take() {
            case .some: perform(.ended)
            case nil: break
            }
        }
    }

    private let coordinateSpace: Space
    private let dwell: HoverDwell
    private let shape: Outline
    private let explicitChannel: SurfaceInteractionChannel?
    private let engagementChanged: (@MainActor (Bool) -> Void)?
    private let perform: (@MainActor (PointerSample) -> Void)?
    private let pressChanged: (@MainActor (Bool) -> Void)?
    private let rest: (threshold: CGFloat, suppress: Bool, perform: @MainActor (HoverPhase) -> Void)?

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressed
    @Environment(\.surfaceInteractionChannel) private var environmentChannel
    @Environment(\.windowInputTracker) private var inputTracker
    @State private var tracker = Tracker()
    @State private var pending: PendingSchedule?

    private var channel: SurfaceInteractionChannel? { engagementChanged == nil ? explicitChannel ?? environmentChannel : nil }
    private var allowed: Bool { isEnabled && !suppressed }
    private var tracksPrimaryPress: Bool { pressChanged != nil || (perform != nil && channel != nil) }

    init(
        coordinateSpace: Space, dwell: HoverDwell, shape: Outline, explicitChannel: SurfaceInteractionChannel? = nil, engagementChanged: (@MainActor (Bool) -> Void)? = nil,
        perform: (@MainActor (PointerSample) -> Void)? = nil, pressChanged: (@MainActor (Bool) -> Void)? = nil,
        rest: (threshold: CGFloat, suppress: Bool, perform: @MainActor (HoverPhase) -> Void)? = nil
    ) {
        self.coordinateSpace = coordinateSpace
        self.dwell = dwell
        self.shape = shape
        self.explicitChannel = explicitChannel
        self.engagementChanged = engagementChanged
        self.perform = perform
        self.pressChanged = pressChanged
        self.rest = rest
    }

    private func apply(_ step: HoverIntentState.Step) {
        tracker.machine = step.state
        let requested = step.scheduleDelay.flatMap { delay in step.state.pendingTarget.map { (target: $0, delay: delay) } }
        switch (pending, requested) {
        case (let pending?, let requested?) where pending.target == requested.target && pending.delay == requested.delay: break
        case (_, let requested?):
            tracker.generation &+= 1
            pending = PendingSchedule(generation: tracker.generation, target: requested.target, delay: requested.delay)
        case (_, nil): pending = nil
        }
        switch step.engagementChanged {
        case let engaged?: engagementChanged?(engaged)
        case nil: break
        }
    }

    private func withdrawHover() {
        switch perform {
        case let callback?: tracker.endSamples(perform: callback)
        case nil: break
        }
        switch rest {
        case let policy?: tracker.endRest(perform: policy.perform)
        case nil: break
        }
    }

    private func receive(_ local: CGPoint?, modifiers: EventModifiers, timestamp: TimeInterval?) {
        let location = local.flatMap { point -> CGPoint? in
            switch (coordinateSpace.coordinateSpace, tracker.trackingView) {
            case (.local, _): point
            case (_, let view?): tracker.project?(view, point)
            case (_, nil): nil
            }
        }.flatMap { point in point.isFinite ? point : nil }
        tracker.lastLocation = location
        apply(tracker.machine.next(inside: local != nil, allowed: allowed, dwell: dwell))
        switch (allowed, location, tracker.isPressed) {
        case (true, let location?, _):
            switch rest {
            case let policy?: tracker.filter(location, suppress: policy.suppress, perform: policy.perform)
            case nil: break
            }
            tracker.velocityFilter = timestamp.map { tracker.velocityFilter.advancing(to: location, timestamp: $0) } ?? tracker.velocityFilter
        case (true, nil, true):
            switch rest {
            case let policy?: tracker.endRest(perform: policy.perform)
            case nil: break
            }
            tracker.velocityFilter.reset()
        default:
            withdrawHover()
            return
        }
        let input = FocusModalityTracker.PointerInput(buttons: inputTracker?.pointerInput.buttons ?? [], modifiers: modifiers)
        switch perform {
        case let callback?: tracker.sample(channel: channel, input: input, perform: callback)
        case nil: break
        }
    }

    private func beginPress(_ event: NSEvent) -> Bool {
        switch allowed && tracksPrimaryPress && !event.modifierFlags.contains(.control) ? tracker.trackingView?.synchronizePointer(with: event) : nil {
        case let location?:
            tracker.isPressed = true
            receive(location, modifiers: EventModifiers(appKitFlags: event.modifierFlags), timestamp: event.timestamp)
            pressChanged?(true)
            return true
        case nil: return false
        }
    }

    private func movePress(_ event: NSEvent) {
        switch tracker.trackingView {
        case let view? where allowed && tracker.isPressed: receive(view.synchronizePointer(with: event), modifiers: EventModifiers(appKitFlags: event.modifierFlags), timestamp: event.timestamp)
        default: break
        }
    }

    private func clearPress() {
        let notify = exchange(&tracker.isPressed, with: false) ? pressChanged : nil
        notify?(false)
    }

    private func endPress() {
        clearPress()
        refreshHover()
    }

    @ContentBuilder func body(content: Content) -> some View {
        let tracking = content.overlay {
            GeometryReader { proxy in
                let path = Outline.self == Rectangle.self ? nil : shape.path(in: CGRect(origin: .zero, size: proxy.size))
                let mirrored = shape.layoutDirectionBehavior == .mirrors(in: layoutDirection)
                TrackingHoverRepresentable(
                    isEnabled: nil, options: [.activeAlways, .inVisibleRect, .enabledDuringMouseDrag],
                    trackingPath: mirrored ? path?.applying(CGAffineTransform(translationX: proxy.size.width, y: 0).scaledBy(x: -1, y: 1)) : path,
                    perform: { sample in
                        switch allowed ? sample : nil {
                        case let sample?: receive(sample.location, modifiers: sample.modifiers, timestamp: ProcessInfo.processInfo.systemUptime)
                        case nil: break
                        }
                    }, attach: { view in tracker.trackingView = view }
                ).onChange(of: proxy.frame(in: coordinateSpace), initial: true) { _, frame in
                    tracker.bounds = frame.isFiniteNonEmpty ? frame : .zero
                    refreshHover()
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.onChange(of: allowed, initial: true) { refreshHover() }.onChange(of: dwell) { refreshHover() }.onChange(of: coordinateSpace.coordinateSpace) { refreshHover() }.task(id: pending) {
            switch pending {
            case let current?:
                let delay = await Result(catching: { () async throws(any Error) in try await Task.sleep(for: current.delay) })
                switch delay {
                case .success where !Task.isCancelled && pending == current: apply(tracker.machine.next(on: .dwellCompleted(target: current.target), dwell: dwell))
                case .success, .failure: break
                }
            case nil: break
            }
        }.onChange(of: rest?.threshold, initial: true) { _, threshold in
            switch threshold {
            case let value?: tracker.restFilter.updateThreshold(value)
            case nil: break
            }
        }.onChange(of: rest?.suppress, initial: true) { wasSuppressed, suppressed in
            switch (wasSuppressed, suppressed, rest) {
            case (_, true?, let rest?), (true?, false?, let rest?):
                tracker.restFilter.suppress(at: NSEvent.mouseLocation)
                tracker.endRest(perform: rest.perform)
            default: break
            }
        }.onDisappear {
            clearPress()
            apply(tracker.machine.next(on: .disappeared, dwell: dwell))
            tracker.lastLocation = nil
            tracker.restFilter.reset()
            withdrawHover()
        }

        let pointerInput = allowed && perform != nil ? inputTracker?.pointerInput : nil
        let sampled = tracking.onChange(of: inputTracker.map(ObjectIdentifier.init)) {
            clearPress()
            refreshHover()
        }.onChange(of: tracksPrimaryPress) { refreshHover() }.onChange(of: channel.map(ObjectIdentifier.init), refreshHover).onChange(of: pointerInput) { _, input in
            switch input {
            case let input? where tracker.isPressed && !input.buttons.contains(MouseButton.left): endPress()
            case let input?:
                switch perform {
                case let callback?: tracker.sample(channel: channel, input: input, perform: callback)
                case nil: break
                }
            case nil: break
            }
        }

        switch (coordinateSpace.coordinateSpace, tracksPrimaryPress) {
        case (.local, false): sampled
        default:
            sampled.gesture(
                PointerGesture(space: coordinateSpace, tracker: tracker, refresh: refreshHover, beginPress: allowed && tracksPrimaryPress ? beginPress : nil, movePress: movePress, endPress: endPress))
        }
    }

    private func refreshHover() {
        switch (allowed, tracksPrimaryPress) {
        case (true, true): break
        default: clearPress()
        }
        receive(allowed ? tracker.trackingView?.synchronizePointer() : nil, modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags), timestamp: nil)
    }
}

private struct TrackingHoverRepresentable: NSViewRepresentable {
    let isEnabled: Bool?
    let options: NSTrackingArea.Options
    var trackingPath: Path?
    let perform: @MainActor (TrackingHoverSample) -> Void
    var attach: (@MainActor (TrackingHoverView) -> Void)?

    func makeNSView(context: Context) -> TrackingHoverView {
        let view = TrackingHoverView(options: options, onHover: perform)
        updateNSView(view, context: context)
        attach?(view)
        return view
    }

    func updateNSView(_ view: TrackingHoverView, context: Context) {
        view.options = options
        view.onHover = perform
        view.trackingPath = trackingPath
        view.isTrackingEnabled = isEnabled.map { $0 && context.environment.isEnabled && !context.environment.suppressesPointerHover } ?? true
    }

    static func dismantleNSView(_ view: TrackingHoverView, coordinator _: Void) { view.resetTracking() }
}
