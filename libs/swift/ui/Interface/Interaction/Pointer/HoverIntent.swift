internal import AppKit
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import Observation
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct HoverDwell: Equatable, Hashable, Sendable {
    public static let immediate = Self(enterDelay: .zero, exitDelay: .zero)
    public static let asymmetric = Self(enterDelay: .milliseconds(90), exitDelay: .milliseconds(220))
    public static let tooltip = Self(enterDelay: .milliseconds(500), exitDelay: .milliseconds(250))

    public let enterDelay: Duration
    public let exitDelay: Duration

    public init(enterDelay: Duration = .zero, exitDelay: Duration = .zero) {
        self.enterDelay = max(.zero, enterDelay)
        self.exitDelay = max(.zero, exitDelay)
    }
}

public struct HoverIntentState: Equatable, Sendable {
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

    public private(set) var isInside = false
    public private(set) var isAllowed: Bool
    private var engagement: Engagement = .idle

    public init(isAllowed: Bool = true) { self.isAllowed = isAllowed }

    private init(isInside: Bool, isAllowed: Bool, engagement: Engagement) {
        self.isInside = isInside
        self.isAllowed = isAllowed
        self.engagement = engagement
    }

    public var isEngaged: Bool { engagement == .engaged || engagement == .exiting }

    public var pendingTarget: Bool? {
        switch engagement {
        case .entering: true
        case .exiting: false
        case .idle, .engaged: nil
        }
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

    public init(threshold: CGFloat = 2) { self.init(threshold: threshold, origin: nil) }

    private init(threshold: CGFloat, origin: CGPoint?) {
        self.threshold = threshold.isFinite ? max(0, threshold) : 2
        self.origin = origin
    }

    public var isSuppressed: Bool { origin != nil }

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

    fileprivate func with(threshold: CGFloat) -> Self { Self(threshold: threshold, origin: origin) }
}

struct PointerHoverResponse {
    struct Intent {
        let dwell: @MainActor () -> HoverDwell
        let action: @MainActor (Bool) -> Void
    }

    struct Rest {
        let threshold: CGFloat
        let suppress: Bool
        let perform: @MainActor (HoverPhase) -> Void
    }

    struct Sampling {
        let channel: SurfaceInteractionChannel?
        let perform: @MainActor (PointerSample) -> Void
    }

    struct Press { let changed: (@MainActor (Bool) -> Void)? }

    var intent: Intent?
    var rest: Rest?
    var sampling: Sampling?
    var press: Press?

    var isEmpty: Bool { intent == nil && rest == nil && sampling == nil && press?.changed == nil }
}

@MainActor private final class PointerHoverTracker {
    private var bounds: CGRect = .zero
    private var response = PointerHoverResponse()
    private var allowed = false
    private var pointer: CGPoint?
    private var isPressed = false
    private var machine = HoverIntentState()
    private var dwell: (target: Bool, delay: Duration, task: Task<Void, Never>)?
    private var rest = RestFilter()
    private var restLocation: CGPoint?
    private var velocity = PointerVelocityFilter()
    private var latest: PointerSample?
    private var window: WindowObservation?
    private var input: FocusModalityTracker?
    private var observesInput = false
    private weak var channel: SurfaceInteractionChannel?
    private let source = UUID()

    isolated deinit {
        dwell?.task.cancel()
        channel?.update(nil, from: source)
    }

    private static var pointerEvent: NSEvent? {
        NSApp.currentEvent.flatMap { event in
            switch event.type {
            case .mouseMoved, .mouseEntered, .mouseExited, .scrollWheel, .leftMouseDown, .leftMouseDragged, .leftMouseUp: event
            default: nil
            }
        }
    }

    // --- [EVENTS]

    func receive(_ location: CGPoint?, allowed: Bool, response: PointerHoverResponse) {
        self.allowed = allowed
        self.response = response
        update(location, at: ProcessInfo.processInfo.systemUptime) { machine, dwell in machine.next(inside: location != nil, allowed: allowed, dwell: dwell) }
    }

    func resize(_ frame: CGRect) {
        bounds = frame
        receive(pointer, allowed: allowed, response: response)
    }

    func regate(allowed: Bool, suppressChanged: Bool, response: PointerHoverResponse) {
        rest = suppressChanged ? rest.suppressing(at: NSEvent.mouseLocation) : rest
        receive(pointer, allowed: allowed, response: response)
    }

    func press(_ transition: Drag.Transition, contains: (CGPoint, CGRect) -> Bool, response: PointerHoverResponse) {
        self.response = response
        switch (transition.phase, transition.sample) {
        case (.active, let drag?):
            let began = !isPressed
            let location = bounds.isEmpty ? pointer : contains(drag.location, bounds) ? drag.location : nil
            isPressed = true
            update(location, at: drag.timestamp) { machine, dwell in machine.next(inside: location != nil, allowed: self.allowed, dwell: dwell) }
            (began ? response.press?.changed : nil)?(true)
        case (.ended, _), (.cancelled, _): release(at: pointer)
        default: break
        }
    }

    func disappear(_ response: PointerHoverResponse) {
        self.response = response
        let ended = isPressed
        isPressed = false
        rest.reset()
        dwell?.task.cancel()
        dwell = nil
        update(nil, at: nil) { machine, dwell in machine.next(on: .disappeared, dwell: dwell) }
        window = nil
        input = nil
        observesInput = false
        channel?.update(nil, from: source)
        channel = nil
        (ended ? response.press?.changed : nil)?(false)
    }

    private func release(at location: CGPoint?) {
        let ended = isPressed
        isPressed = false
        receive(location, allowed: allowed, response: response)
        (ended ? response.press?.changed : nil)?(false)
    }

    private func update(_ location: CGPoint?, at timestamp: TimeInterval?, transition: (HoverIntentState, HoverDwell) -> HoverIntentState.Step) {
        pointer = location
        let lit = allowed ? location : nil
        attach(allowed && (location != nil || isPressed) && !response.isEmpty)
        switch response.intent {
        case let intent?: advance(transition(machine, intent.dwell()), intent)
        case nil: break
        }
        switch response.rest {
        case let policy?: filter(lit, policy)
        case nil: break
        }
        switch response.sampling {
        case let sampling?: sample(lit, at: timestamp, sampling)
        case nil: break
        }
    }

    // --- [OBSERVATION]

    private func attach(_ lit: Bool) {
        let host = lit ? Self.pointerEvent?.window : nil
        switch (lit, window, host) {
        case (false, _, _):
            window = nil
            observesInput = false
        case (true, nil, let host?):
            window = WindowObservation(for: host) { [weak self, weak host] event, state in
                switch (event, WindowInputInterruption.classify(event, state: state, window: host)) {
                case (.willClose, _), (_, .visibility?): self?.release(at: nil)
                default: break
                }
            }
        default: break
        }
        input = lit ? input ?? (response.sampling == nil ? nil : host.map(FocusModalityTracker.for)) : nil
    }

    private func pressedButtons() -> MouseButton.Mask {
        switch (observesInput, input) {
        case (_, nil): return []
        case (true, let input?): return input.pointerInput.buttons
        case (false, let input?):
            observesInput = true
            return withObservationTracking {
                input.pointerInput.buttons
            } onChange: { [weak self] in
                Task { @MainActor in self?.inputChanged() }
            }
        }
    }

    private func inputChanged() {
        observesInput = false
        receive(pointer, allowed: allowed, response: response)
    }

    // --- [RESPONSES]

    private func advance(_ step: HoverIntentState.Step, _ intent: PointerHoverResponse.Intent) {
        machine = step.state
        let requested = step.state.pendingTarget.flatMap { target in step.scheduleDelay.map { delay in (target: target, delay: delay) } }
        switch (dwell, requested) {
        case (let pending?, let requested?) where pending.target == requested.target && pending.delay == requested.delay: break
        case (let pending, let requested?):
            pending?.task.cancel()
            let task = Task { [weak self] in
                switch await Result(catching: { () async throws(any Error) in try await Task.sleep(for: requested.delay) }) {
                case .success: self?.completeDwell(requested.target)
                case .failure: break
                }
            }
            dwell = (requested.target, requested.delay, task)
        case (let pending, nil):
            pending?.task.cancel()
            dwell = nil
        }
        switch step.engagementChanged {
        case let engaged?: intent.action(engaged)
        case nil: break
        }
    }

    private func completeDwell(_ target: Bool) {
        switch response.intent {
        case let intent?: advance(machine.next(on: .dwellCompleted(target: target), dwell: intent.dwell()), intent)
        case nil: break
        }
    }

    private func filter(_ location: CGPoint?, _ policy: PointerHoverResponse.Rest) {
        switch location {
        case let location?:
            let anchor = NSEvent.mouseLocation
            let base = rest.with(threshold: policy.threshold)
            let evaluation = policy.suppress ? (accepted: false, next: base.suppressing(at: anchor)) : base.evaluating(anchor)
            let previous = restLocation
            rest = evaluation.next
            restLocation = policy.suppress ? nil : evaluation.accepted ? location : previous
            switch (previous, restLocation) {
            case (.some, nil): policy.perform(.ended)
            case (_, let current?) where evaluation.accepted: policy.perform(.active(current))
            default: break
            }
        case nil:
            switch restLocation.take() {
            case .some: policy.perform(.ended)
            case nil: break
            }
        }
    }

    private func sample(_ location: CGPoint?, at timestamp: TimeInterval?, _ sampling: PointerHoverResponse.Sampling) {
        switch (location, isPressed ? latest?.location : nil) {
        case (let location?, _):
            velocity = timestamp.map { velocity.advancing(to: location, timestamp: $0) } ?? velocity
            publish(location, isInside: true, sampling)
        case (nil, let held?):
            velocity.reset()
            publish(held, isInside: false, sampling)
        case (nil, nil):
            channel?.update(nil, from: source)
            channel = nil
            velocity.reset()
            switch latest.take() {
            case let last?: sampling.perform(PointerSample(location: last.location, modifiers: last.modifiers))
            case nil: break
            }
        }
    }

    private func publish(_ location: CGPoint, isInside: Bool, _ sampling: PointerHoverResponse.Sampling) {
        let next = PointerSample(location: location, velocity: velocity.velocity, modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags), pressedButtons: pressedButtons(), isInside: isInside)
        let previous = latest
        latest = next
        switch channel {
        case let stale? where stale !== sampling.channel: stale.update(nil, from: source)
        default: break
        }
        channel = sampling.channel
        sampling.channel?.update(next.surfaceInteraction(in: bounds.size, at: bounds.origin, phase: isPressed ? .pressed : nil), from: source)
        switch previous {
        case let previous? where previous == next: break
        default: sampling.perform(next)
        }
    }
}

struct PointerHoverModifier<Space: CoordinateSpaceProtocol, Outline: Shape>: ViewModifier {
    private struct Gate: Equatable {
        let allowed: Bool
        let suppress: Bool
        let channel: ObjectIdentifier?
    }

    let shape: Outline
    let coordinateSpace: Space
    let response: PointerHoverResponse
    var isEnabled = true

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.suppressesPointerHover) private var suppressed
    @State private var tracker = PointerHoverTracker()

    @ContentBuilder func body(content: Content) -> some View {
        let gate = Gate(allowed: isEnabled && environmentEnabled && !suppressed, suppress: response.rest?.suppress ?? false, channel: response.sampling?.channel.map(ObjectIdentifier.init))
        let hovered = outlined(content).onContinuousHover(coordinateSpace: coordinateSpace) { phase in
            switch phase {
            case .active(let location): tracker.receive(location.isFinite ? location : nil, allowed: gate.allowed, response: response)
            case .ended: tracker.receive(nil, allowed: gate.allowed, response: response)
            }
        }.background {
            response.sampling?.channel.map { _ in
                GeometryReader { proxy in SwiftUI.Color.clear.onChange(of: proxy.frame(in: coordinateSpace), initial: true) { _, frame in tracker.resize(frame.isFiniteNonEmpty ? frame : .zero) } }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }.onChange(of: gate) { previous, current in tracker.regate(allowed: current.allowed, suppressChanged: previous.suppress != current.suppress, response: response) }.onDisappear {
            tracker.disappear(response)
        }
        switch response.press {
        case let press?:
            hovered.pointerPress(coordinateSpace: coordinateSpace, isEnabled: gate.allowed && (response.sampling != nil || press.changed != nil)) { transition in
                tracker.press(transition, contains: { point, bounds in bounds.contains(point) && (Outline.self == Rectangle.self || shape.path(in: bounds).contains(point)) }, response: response)
            }
        case nil: hovered
        }
    }

    @ContentBuilder private func outlined(_ content: Content) -> some View {
        switch Outline.self == Rectangle.self {
        case true: content
        case false: content.contentShape(.interaction, shape)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var suppressesPointerHover = false }

extension View {
    public func onHoverIntent(in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate, _ action: @escaping @MainActor (Bool) -> Void) -> some View {
        onHoverIntent(in: shape, dwell: { dwell }, isEnabled: true, action)
    }

    public func onHoverIntent<ID: Equatable>(_ id: ID, tracking hovered: Binding<ID?>, in shape: some Shape = Rectangle(), dwell: HoverDwell = .immediate) -> some View {
        onHoverIntent(in: shape, dwell: dwell) { inside in hovered.commit(inside ? id : hovered.wrappedValue == id ? nil : hovered.wrappedValue) }
    }

    func onHoverIntent(in shape: some Shape = Rectangle(), dwell: @escaping @MainActor () -> HoverDwell, isEnabled: Bool, _ action: @escaping @MainActor (Bool) -> Void) -> some View {
        modifier(PointerHoverModifier(shape: shape, coordinateSpace: .local, response: PointerHoverResponse(intent: .init(dwell: dwell, action: action)), isEnabled: isEnabled))
    }

    public func onRestFilteredHover(
        threshold: CGFloat = 2, coordinateSpace: some CoordinateSpaceProtocol = .local, suppress: Bool = false, perform: @escaping @MainActor (HoverPhase) -> Void
    ) -> some View {
        modifier(PointerHoverModifier(shape: Rectangle(), coordinateSpace: coordinateSpace, response: PointerHoverResponse(rest: .init(threshold: threshold, suppress: suppress, perform: perform))))
    }

    public func onPointerSample(
        in shape: some Shape = Rectangle(), coordinateSpace: some CoordinateSpaceProtocol = .local, channel: SurfaceInteractionChannel? = nil, isEnabled: Bool = true,
        perform: @escaping @MainActor (PointerSample) -> Void = { _ in }
    ) -> some View {
        modifier(
            PointerHoverModifier(
                shape: shape, coordinateSpace: coordinateSpace,
                response: PointerHoverResponse(sampling: .init(channel: channel, perform: perform), press: channel.map { _ in PointerHoverResponse.Press(changed: nil) }), isEnabled: isEnabled))
    }

    public func suppressesPointerHover(_ suppressed: Bool = true) -> some View { transformEnvironment(\.suppressesPointerHover) { inherited in inherited = inherited || suppressed } }
}
