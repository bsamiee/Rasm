public import AppKit
internal import Combine
public import CoreGraphics
public import Foundation
public import SwiftUI
internal import Desktop
internal import Pointer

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
            switch options {
            case oldValue: break
            default: refreshTrackingArea()
            }
        }
    }

    public var onHover: (@MainActor (TrackingHoverSample) -> Void)?
    public var isInside: Bool { trackingLocation != nil }

    private var trackingLocation: CGPoint?
    private var activeArea: NSTrackingArea?
    private var observation: WindowObservation?
    private var mouseMoves: MouseMoveDelivery?

    public init(frame: NSRect = .zero, options: NSTrackingArea.Options = [.activeAlways, .inVisibleRect], onHover: (@MainActor (TrackingHoverSample) -> Void)? = nil) {
        self.options = options.hoverTracking
        self.onHover = onHover
        super.init(frame: frame)
        setAccessibilityElement(false)
    }

    @available(*, unavailable) public required init?(coder _: NSCoder) { nil }

    isolated deinit { clearTrackingArea() }

    // --- [GEOMETRY]

    public override var isFlipped: Bool { true }

    public override func hitTest(_: NSPoint) -> NSView? { nil }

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
            WindowObservation(for: window) { [weak self, weak window] event, state in
                switch event {
                case .willClose: self?.resetTracking()
                case .willMiniaturize: self?.suspendTracking()
                case .deminiaturized: self?.refreshTrackingArea()
                case .changedOcclusion where state.isOccluded: self?.emitExitIfNeeded()
                case .resignedKey where self?.options.contains(.activeInKeyWindow) == true: self?.emitExitIfNeeded()
                case .willResignActive where self?.options.contains(.activeInActiveApp) == true: self?.emitExitIfNeeded()
                case .changedOcclusion, .becameKey, .applicationActivated, .moved, .resized, .changedScreen, .screenParametersChanged, .activeSpaceChanged:
                    window.map { self?.reconcilePointer(in: $0) }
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

    private func clearTrackingArea() { activeArea.take().map(removeTrackingArea) }

    private func suspendTracking() {
        clearTrackingArea()
        mouseMoves = nil
        emitExitIfNeeded()
    }

    private func refreshTrackingArea() {
        switch (isTrackingEnabled && !isHiddenOrHasHiddenAncestor, unsafe window) {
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
            reconcilePointer(in: window)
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
            emitMovement(at: point, modifiers: EventModifiers(appKitFlags: event.modifierFlags))
        default: break
        }
    }

    public override func mouseExited(with event: NSEvent) {
        switch (event.window === (unsafe window), event.type == .mouseExited ? event.trackingArea : nil) {
        case (true, let area) where area == nil || area === activeArea: emitExitIfNeeded(modifiers: EventModifiers(appKitFlags: event.modifierFlags))
        default: break
        }
    }

    private func reconcilePointer(in window: NSWindow) {
        let active =
            switch options.intersection([.activeAlways, .activeInKeyWindow, .activeInActiveApp, .activeWhenFirstResponder]) {
            case .activeInKeyWindow: window.isKeyWindow
            case .activeInActiveApp: NSApp.isActive
            case .activeWhenFirstResponder: window.firstResponder === self
            default: true
            }
        let pointer = NSEvent.mouseLocation
        let location = convert(window.convertPoint(fromScreen: pointer), from: nil)
        let rect = options.contains(.inVisibleRect) ? visibleRect : bounds
        let eligible = active && isTrackingEnabled && !isHiddenOrHasHiddenAncestor && window.isVisible && window.isOnActiveSpace && rect.contains(location)
        let modifiers = EventModifiers(appKitFlags: NSEvent.modifierFlags)
        let visibleLocation = eligible && NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: 0) == window.windowNumber ? location : nil
        switch visibleLocation {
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

    private func emitExitIfNeeded(modifiers: EventModifiers = []) { trackingLocation.take().map { _ in onHover?(TrackingHoverSample(phase: .exited, modifiers: modifiers)) } }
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
        dwell: HoverDwell = .immediate, coordinateSpace: some CoordinateSpaceProtocol = .local, onSample: (@MainActor (PointerSample) -> Void)? = nil, _ action: @escaping @MainActor (Bool) -> Void
    ) -> some View {
        let tracking = modifier(PointerHoverModifier(coordinateSpace: coordinateSpace, dwell: dwell, engagementChanged: action, perform: onSample))
        switch onSample {
        case nil: tracking
        case .some: tracking.windowFocusScope()
        }
    }

    public func onPointerSample(
        coordinateSpace: some CoordinateSpaceProtocol = .local, channel: SurfaceInteractionChannel? = nil, perform: @escaping @MainActor (PointerSample) -> Void = { _ in }
    ) -> some View { modifier(PointerHoverModifier(coordinateSpace: coordinateSpace, dwell: .immediate, explicitChannel: channel, perform: perform)).windowFocusScope() }

    public func suppressesPointerHover(_ suppressed: Bool = true) -> some View { transformEnvironment(\.suppressesPointerHover) { inherited in inherited = inherited || suppressed } }

    public func onRestFilteredHover(
        threshold: CGFloat = 2, coordinateSpace: some CoordinateSpaceProtocol = .local, suppress: Bool = false, perform: @escaping @MainActor (HoverPhase) -> Void
    ) -> some View { modifier(PointerHoverModifier(coordinateSpace: coordinateSpace, dwell: .immediate, rest: (threshold, suppress, perform))) }

    public func onTrackingHover(isEnabled: Bool = true, options: NSTrackingArea.Options = [.activeAlways, .inVisibleRect], perform: @escaping @MainActor (TrackingHoverSample) -> Void) -> some View {
        overlay { TrackingHoverRepresentable(isEnabled: isEnabled, options: options, perform: perform).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct PointerHoverModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    private struct PendingSchedule: Equatable {
        let generation: UInt64
        let target: Bool
        let delay: Duration
    }

    @MainActor private final class Tracker {
        var machine = HoverIntentState()
        var generation: UInt64 = 0
        var velocityFilter = PointerVelocityFilter()
        var lastLocation: CGPoint?
        var restFilter = RestFilter()
        var bounds: CGRect = .zero { didSet { updateContribution() } }
        private var restLocation: CGPoint?
        private weak var activeChannel: SurfaceInteractionChannel?
        private var latestSample: PointerSample?
        private let source = UUID()

        isolated deinit { activeChannel?.update(nil, from: source) }

        func sample(channel: SurfaceInteractionChannel?, input: FocusModalityTracker.PointerInput, perform: @MainActor (PointerSample) -> Void) {
            switch lastLocation {
            case let location?:
                switch activeChannel {
                case let previous? where previous !== channel: previous.update(nil, from: source)
                default: break
                }
                activeChannel = channel
                let sample = PointerSample(location: location, velocity: velocityFilter.velocity, modifiers: input.modifiers, pressedButtons: input.buttons, isInside: true)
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

        private func updateContribution() { activeChannel?.update(latestSample?.surfaceInteraction(in: bounds.size, at: bounds.origin), from: source) }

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

    let coordinateSpace: Space
    let dwell: HoverDwell
    var explicitChannel: SurfaceInteractionChannel?
    var engagementChanged: (@MainActor (Bool) -> Void)?
    var perform: (@MainActor (PointerSample) -> Void)?
    var rest: (threshold: CGFloat, suppress: Bool, perform: @MainActor (HoverPhase) -> Void)?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressed
    @Environment(\.surfaceInteractionChannel) private var environmentChannel
    @Environment(\.windowInputTracker) private var inputTracker
    @State private var tracker = Tracker()
    @State private var pending: PendingSchedule?

    private var channel: SurfaceInteractionChannel? { engagementChanged == nil ? explicitChannel ?? environmentChannel : nil }
    private var allowed: Bool { isEnabled && !suppressed }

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
        step.engagementChanged.map { engagementChanged?($0) }
    }

    private func withdrawHover() {
        perform.map { tracker.endSamples(perform: $0) }
        rest.map { tracker.endRest(perform: $0.perform) }
    }

    private func presentHover(at location: CGPoint, timestamp: TimeInterval? = nil) {
        rest.map { policy in tracker.filter(location, suppress: policy.suppress, perform: policy.perform) }
        perform.map { perform in
            tracker.velocityFilter = timestamp.map { tracker.velocityFilter.advancing(to: location, timestamp: $0) } ?? tracker.velocityFilter
            let input = FocusModalityTracker.PointerInput(buttons: inputTracker?.pointerInput.buttons ?? [], modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags))
            tracker.sample(channel: channel, input: input, perform: perform)
        }
    }

    private func receive(_ phase: HoverPhase) {
        let location: CGPoint? =
            switch phase {
            case .active(let location) where location.isFinite: location
            default: nil
            }
        tracker.lastLocation = location
        apply(tracker.machine.next(inside: location != nil, allowed: allowed, dwell: dwell))
        switch allowed ? location : nil {
        case let location?: presentHover(at: location, timestamp: ProcessInfo.processInfo.systemUptime)
        case nil: withdrawHover()
        }
    }

    func body(content: Content) -> some View {
        let tracking = content.onContinuousHover(coordinateSpace: coordinateSpace, perform: receive).onChange(of: allowed, initial: true) { _, allowed in
            apply(tracker.machine.next(on: .eligibilityChanged(allowed: allowed), dwell: dwell))
            refreshHover()
        }.onChange(of: dwell) { _, _ in apply(tracker.machine.next(on: .eligibilityChanged(allowed: allowed), dwell: dwell)) }.task(id: pending) {
            switch pending {
            case let current?:
                do {
                    try await ContinuousClock.continuous.sleep(for: current.delay)
                    try Task.checkCancellation()
                    switch pending {
                    case current: apply(tracker.machine.next(on: .dwellCompleted(target: current.target), dwell: dwell))
                    default: break
                    }
                } catch {}
            case nil: break
            }
        }.onChange(of: rest?.threshold, initial: true) { _, threshold in threshold.map { tracker.restFilter.updateThreshold($0) } }.onChange(of: rest?.suppress, initial: true) { _, suppressed in
            switch (suppressed, rest) {
            case (true?, let rest?):
                tracker.restFilter.suppress(at: NSEvent.mouseLocation)
                tracker.endRest(perform: rest.perform)
            default: break
            }
        }.onDisappear {
            apply(tracker.machine.next(on: .disappeared, dwell: dwell))
            tracker.lastLocation = nil
            tracker.restFilter.reset()
            withdrawHover()
        }

        switch perform {
        case let perform?:
            let pointerEvents = allowed ? inputTracker?.pointerEvents : nil
            tracking.background {
                GeometryReader { geometry in Color.clear.onChange(of: geometry.frame(in: coordinateSpace), initial: true) { _, frame in tracker.bounds = frame.isFiniteNonEmpty ? frame : .zero } }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }.onChange(of: inputTracker.map(ObjectIdentifier.init), refreshHover).onChange(of: channel.map(ObjectIdentifier.init), refreshHover).onReceive(
                pointerEvents ?? FocusModalityTracker.noPointerEvents
            ) { input in tracker.sample(channel: channel, input: input, perform: perform) }
        case nil: tracking
        }
    }

    private func refreshHover() {
        switch allowed ? tracker.lastLocation : nil {
        case let location?: presentHover(at: location)
        case nil: withdrawHover()
        }
    }
}

private struct TrackingHoverRepresentable: NSViewRepresentable {
    let isEnabled: Bool
    let options: NSTrackingArea.Options
    let perform: @MainActor (TrackingHoverSample) -> Void

    func makeNSView(context: Context) -> TrackingHoverView {
        let view = TrackingHoverView(options: options, onHover: perform)
        view.isTrackingEnabled = isEnabled && context.environment.isEnabled && !context.environment.suppressesPointerHover
        return view
    }

    func updateNSView(_ view: TrackingHoverView, context: Context) {
        view.options = options
        view.onHover = perform
        view.isTrackingEnabled = isEnabled && context.environment.isEnabled && !context.environment.suppressesPointerHover
    }

    static func dismantleNSView(_ view: TrackingHoverView, coordinator _: Void) { view.resetTracking() }
}
