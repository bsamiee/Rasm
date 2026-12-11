public import AppKit
public import CoreGraphics
public import Foundation
public import Motion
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

    private enum Engagement: Equatable, Sendable {
        case idle, entering, engaged, exiting
    }

    // --- [STATE]

    public private(set) var isInside = false
    public private(set) var isAllowed: Bool
    private var engagement: Engagement = .idle

    public var isEngaged: Bool {
        engagement == .engaged || engagement == .exiting
    }

    public var pendingTarget: Bool? {
        switch engagement {
            case .entering: true
            case .exiting: false
            case .idle, .engaged: nil
        }
    }

    public init(isAllowed: Bool = true) {
        self.isAllowed = isAllowed
    }

    // --- [TRANSITIONS]

    public func next(on event: Event, dwell: HoverDwell) -> Step {
        var next = self
        switch event {
            case .pointerChanged(let inside):
                next.isInside = inside
            case .eligibilityChanged(let allowed):
                next.isAllowed = allowed
            case .dwellCompleted(let target):
                guard pendingTarget == target else {
                    return Step(engagementChanged: nil, scheduleDelay: nil, state: self)
                }
            case .disappeared:
                next.isInside = false
        }

        let desired = next.isAllowed && next.isInside
        let delay = desired ? dwell.enterDelay : dwell.exitDelay
        next.engagement =
            switch (next.isAllowed, event, desired, isEngaged, delay > .zero) {
                case (false, _, _, _, _), (_, .disappeared, _, _, _): .idle
                case (_, .dwellCompleted, true, _, _): .engaged
                case (_, .dwellCompleted, false, _, _): .idle
                case (_, _, true, true, _), (_, _, true, false, false): .engaged
                case (_, _, false, false, _), (_, _, false, true, false): .idle
                case (_, _, true, false, true): .entering
                case (_, _, false, true, true): .exiting
            }
        return Step(
            engagementChanged: next.isEngaged != isEngaged ? next.isEngaged : nil,
            scheduleDelay: next.pendingTarget.map { $0 ? dwell.enterDelay : dwell.exitDelay },
            state: next,
        )
    }
}

public struct RestFilter: Equatable, Sendable {
    public private(set) var threshold: CGFloat
    public private(set) var origin: CGPoint?

    public var isSuppressed: Bool { origin != nil }

    public init(threshold: CGFloat = 2) {
        self.threshold = threshold.isFinite ? max(0, threshold) : 2
    }

    public func evaluating(_ point: CGPoint) -> (accepted: Bool, next: Self) {
        guard point.isFinite else { return (false, self) }
        guard let origin else { return (true, self) }
        guard hypot(point.x - origin.x, point.y - origin.y) > threshold else { return (false, self) }
        var next = self
        next.origin = nil
        return (true, next)
    }

    public mutating func suppress(at point: CGPoint) {
        guard point.isFinite else { return }
        origin = point
    }

    public mutating func accepts(_ point: CGPoint) -> Bool {
        let (accepted, next) = evaluating(point)
        self = next
        return accepted
    }

    public mutating func reset() {
        origin = nil
    }

    fileprivate mutating func updateThreshold(_ value: CGFloat) {
        threshold = Self(threshold: value).threshold
    }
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

@MainActor
public final class TrackingHoverView: NSView {
    // --- [STATE]

    public var isTrackingEnabled = true {
        didSet {
            guard isTrackingEnabled != oldValue else { return }
            if !isTrackingEnabled { emitExitIfNeeded() }
            refreshTrackingArea()
        }
    }

    public var options: NSTrackingArea.Options {
        didSet {
            options = options.hoverTracking
            guard options != oldValue else { return }
            refreshTrackingArea()
        }
    }

    public var onHover: (@MainActor (TrackingHoverSample) -> Void)?
    public private(set) var isInside = false

    private var activeArea: NSTrackingArea?

    public init(
        frame: NSRect = .zero,
        options: NSTrackingArea.Options = [.activeAlways, .inVisibleRect],
        onHover: (@MainActor (TrackingHoverSample) -> Void)? = nil,
    ) {
        self.options = options.hoverTracking
        self.onHover = onHover
        super.init(frame: frame)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        if let activeArea { removeTrackingArea(activeArea) }
    }

    // --- [GEOMETRY]

    public override var isFlipped: Bool { true }

    public override func hitTest(_: NSPoint) -> NSView? { nil }

    // --- [LIFECYCLE]

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== (unsafe window) {
            emitExitIfNeeded()
            clearTrackingArea()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshTrackingArea()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        emitExitIfNeeded()
        clearTrackingArea()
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
        guard let activeArea else { return }
        removeTrackingArea(activeArea)
        self.activeArea = nil
    }

    private func refreshTrackingArea() {
        clearTrackingArea()
        guard isTrackingEnabled, !isHiddenOrHasHiddenAncestor, let window = unsafe self.window else { return }
        if !window.acceptsMouseMovedEvents { window.acceptsMouseMovedEvents = true }
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        activeArea = area
    }

    // --- [EVENTS]

    public override func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    public override func mouseMoved(with event: NSEvent) {
        guard isTrackingEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        let phase: TrackingHoverSample.Phase = isInside ? .moved(point) : .entered(point)
        isInside = true
        onHover?(TrackingHoverSample(phase: phase, modifiers: EventModifiers(appKitFlags: event.modifierFlags)))
    }

    public override func mouseExited(with event: NSEvent) {
        emitExitIfNeeded(modifiers: EventModifiers(appKitFlags: event.modifierFlags))
    }

    public func resetTracking() {
        emitExitIfNeeded()
        onHover = nil
        clearTrackingArea()
    }

    private func emitExitIfNeeded(modifiers: EventModifiers = []) {
        guard isInside else { return }
        isInside = false
        onHover?(TrackingHoverSample(phase: .exited, modifiers: modifiers))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSTrackingArea.Options {
    fileprivate var hoverTracking: Self {
        let activities: [Self] = [.activeAlways, .activeInKeyWindow, .activeInActiveApp, .activeWhenFirstResponder]
        return subtracting(Self(activities)).union([.mouseEnteredAndExited, .mouseMoved, activities.first(where: contains) ?? .activeAlways])
    }
}

extension EnvironmentValues {
    @Entry public var suppressesPointerHover = false
}

extension View {
    public func onHoverIntent(
        dwell: HoverDwell = .immediate,
        coordinateSpace: some CoordinateSpaceProtocol = .local,
        onSample: (@MainActor (PointerSample) -> Void)? = nil,
        _ action: @escaping @MainActor (Bool) -> Void,
    ) -> some View {
        modifier(PointerHoverModifier(coordinateSpace: coordinateSpace, dwell: dwell, engagementChanged: action, perform: onSample))
    }

    public func onPointerSample(
        coordinateSpace: some CoordinateSpaceProtocol = .local,
        channel: SurfaceInteractionChannel? = nil,
        perform: @escaping @MainActor (PointerSample) -> Void = { _ in },
    ) -> some View {
        modifier(
            PointerHoverModifier(
                coordinateSpace: coordinateSpace,
                dwell: .immediate,
                explicitChannel: channel,
                perform: perform,
            )
        )
    }

    public func suppressesPointerHover(_ suppressed: Bool = true) -> some View {
        environment(\.suppressesPointerHover, suppressed)
    }

    public func onRestFilteredHover(
        threshold: CGFloat = 2,
        coordinateSpace: some CoordinateSpaceProtocol = .local,
        suppress: Bool = false,
        perform: @escaping @MainActor (HoverPhase) -> Void,
    ) -> some View {
        modifier(PointerHoverModifier(coordinateSpace: coordinateSpace, dwell: .immediate, rest: (threshold, suppress, perform)))
    }

    public func onTrackingHover(
        isEnabled: Bool = true,
        options: NSTrackingArea.Options = [.activeAlways, .inVisibleRect],
        perform: @escaping @MainActor (TrackingHoverSample) -> Void,
    ) -> some View {
        overlay {
            TrackingHoverRepresentable(isEnabled: isEnabled, options: options, perform: perform)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct PointerHoverModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    private struct PendingSchedule: Equatable {
        let generation: UInt64
        let target: Bool
        let delay: Duration
    }

    @MainActor
    private final class Tracker {
        var machine = HoverIntentState()
        var generation: UInt64 = 0
        var velocityFilter = PointerVelocityFilter()
        var modifiers: EventModifiers = []
        var lastLocation: CGPoint?
        var boundsSize: CGSize = .zero
        var restFilter = RestFilter()
        var isRestActive = false
        private weak var activeChannel: SurfaceInteractionChannel?

        func sample(
            _ location: CGPoint,
            channel: SurfaceInteractionChannel?,
            perform: @MainActor (PointerSample) -> Void,
        ) {
            if let activeChannel, activeChannel !== channel { activeChannel.reset() }
            activeChannel = channel
            let sample = PointerSample(
                location: location,
                velocity: velocityFilter.velocity,
                modifiers: modifiers,
                pressedButtons: MouseButton.Mask(appKitPressedButtons: NSEvent.pressedMouseButtons),
                isInside: true,
            )
            channel?.update(sample.surfaceInteraction(in: boundsSize))
            perform(sample)
        }

        func endSamples(location: CGPoint?, perform: @MainActor (PointerSample) -> Void) {
            activeChannel?.reset()
            activeChannel = nil
            velocityFilter.reset()
            if let location { perform(PointerSample(location: location, modifiers: modifiers)) }
        }

        func filter(_ location: CGPoint, suppress: Bool, perform: @MainActor (HoverPhase) -> Void) {
            guard !suppress else {
                restFilter.suppress(at: location)
                endRest(perform: perform)
                return
            }
            guard restFilter.accepts(location) else { return }
            isRestActive = true
            perform(.active(location))
        }

        func endRest(perform: @MainActor (HoverPhase) -> Void) {
            guard isRestActive else { return }
            isRestActive = false
            perform(.ended)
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
    @State private var tracker = Tracker()
    @State private var pending: PendingSchedule?

    private var channel: SurfaceInteractionChannel? {
        engagementChanged == nil ? explicitChannel ?? environmentChannel : nil
    }
    private var allowed: Bool { isEnabled && !suppressed }

    private func apply(_ event: HoverIntentState.Event) {
        guard let engagementChanged else { return }
        let step = tracker.machine.next(on: event, dwell: dwell)
        tracker.machine = step.state
        pending = step.scheduleDelay.flatMap { delay in
            step.state.pendingTarget.map { target in
                PendingSchedule(generation: tracker.generation, target: target, delay: delay)
            }
        }
        tracker.generation &+= 1
        if let engaged = step.engagementChanged { engagementChanged(engaged) }
    }

    private func endHover() {
        let location = tracker.lastLocation
        tracker.lastLocation = nil
        tracker.restFilter.reset()
        if let perform { tracker.endSamples(location: location, perform: perform) }
        if let rest { tracker.endRest(perform: rest.perform) }
    }

    private func receive(_ phase: HoverPhase) {
        if tracker.machine.isAllowed != allowed {
            apply(.eligibilityChanged(allowed: allowed))
        }
        let inside =
            switch phase {
                case .active: true
                case .ended: false
            }
        switch (isEnabled, phase) {
            case (true, .active(let location)):
                tracker.lastLocation = location
                if let rest {
                    tracker.filter(location, suppress: rest.suppress, perform: rest.perform)
                }
                if let perform {
                    _ = tracker.velocityFilter.sample(location: location, timestamp: ProcessInfo.processInfo.systemUptime)
                    tracker.sample(location, channel: channel, perform: perform)
                }
            case (false, _), (_, .ended):
                endHover()
        }
        if tracker.machine.isInside != inside {
            apply(.pointerChanged(inside: inside))
        }
    }

    func body(content: Content) -> some View {
        let tracking =
            content
            .onContinuousHover(coordinateSpace: coordinateSpace) { receive($0) }
            .onChange(of: allowed, initial: true) { _, allowed in
                apply(.eligibilityChanged(allowed: allowed))
            }
            .onChange(of: dwell) { _, _ in
                apply(.eligibilityChanged(allowed: allowed))
            }
            .task(id: pending) {
                guard let current = pending else { return }
                do { try await ContinuousClock.continuous.sleep(for: current.delay) } catch { return }
                guard pending == current else { return }
                apply(.dwellCompleted(target: current.target))
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { endHover() }
            }
            .onChange(of: rest?.threshold, initial: true) { _, threshold in
                if let threshold { tracker.restFilter.updateThreshold(threshold) }
            }
            .onChange(of: rest?.suppress) { _, suppressed in
                guard suppressed == true, let rest else { return }
                if let location = tracker.lastLocation { tracker.restFilter.suppress(at: location) }
                tracker.endRest(perform: rest.perform)
            }
            .onDisappear {
                apply(.disappeared)
                endHover()
            }

        switch perform {
            case let perform?:
                tracking
                    .onGeometryChange(for: CGSize.self) { proxy in
                        proxy.size.finiteOrZero
                    } action: { size in
                        tracker.boundsSize = size
                    }
                    .onModifierKeysChanged(mask: .all, initial: true) { _, updated in
                        tracker.modifiers = updated
                        if isEnabled, let location = tracker.lastLocation {
                            tracker.sample(location, channel: channel, perform: perform)
                        }
                    }
            case nil:
                tracking
        }
    }
}

private struct TrackingHoverRepresentable: NSViewRepresentable {
    let isEnabled: Bool
    let options: NSTrackingArea.Options
    let perform: @MainActor (TrackingHoverSample) -> Void

    func makeNSView(context: Context) -> TrackingHoverView {
        let view = TrackingHoverView(options: options, onHover: perform)
        view.isTrackingEnabled = isEnabled && context.environment.isEnabled
        return view
    }

    func updateNSView(_ view: TrackingHoverView, context: Context) {
        view.options = options
        view.onHover = perform
        view.isTrackingEnabled = isEnabled && context.environment.isEnabled
    }

    static func dismantleNSView(_ view: TrackingHoverView, coordinator _: Void) {
        view.resetTracking()
    }
}
