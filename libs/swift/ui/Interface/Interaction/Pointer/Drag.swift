public import AppKit
internal import CoreGraphics
internal import Desktop
public import Foundation
internal import MemberwiseInit
public import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct Drag: Equatable, Sendable {
    public enum Phase: Hashable, Sendable {
        case idle
        case pending
        case active
        case ended
        case cancelled
    }

    public enum AxisLock: Hashable, Sendable {
        case free
        case horizontal
        case vertical
        case dominant(minimumDistance: CGFloat = 0)

        var fixedAxis: Axis? {
            switch self {
            case .free, .dominant: nil
            case .horizontal: .horizontal
            case .vertical: .vertical
            }
        }
    }

    public struct Configuration: Hashable, Sendable {
        public var minimumDistance: CGFloat
        public var axisLock: AxisLock
        public var button: MouseButton
        public var isCancellableByScrollGesture: Bool
        public var cancelsOnEscape: Bool
        public var allowsSimultaneousRecognition: Bool
        public var scrollsAtEdges: Bool

        public init(
            minimumDistance: CGFloat = 2, axisLock: AxisLock = .free, button: MouseButton = .left, isCancellableByScrollGesture: Bool = true, cancelsOnEscape: Bool = true,
            allowsSimultaneousRecognition: Bool = false, scrollsAtEdges: Bool = false
        ) {
            self.minimumDistance = minimumDistance.isFinite ? max(0, minimumDistance) : 2
            self.axisLock = axisLock
            self.button = button
            self.isCancellableByScrollGesture = isCancellableByScrollGesture
            self.cancelsOnEscape = cancelsOnEscape
            self.allowsSimultaneousRecognition = allowsSimultaneousRecognition
            self.scrollsAtEdges = scrollsAtEdges
        }

        fileprivate var rule: Contact.Rule {
            Contact.Rule(buttons: MouseButton.Mask(button), isExclusive: !allowsSimultaneousRecognition, isCancelledByEscape: cancelsOnEscape, isCancelledByScrolling: isCancellableByScrollGesture)
        }
    }

    public struct Sample: Equatable, Sendable {
        public let startLocation: CGPoint
        public let location: CGPoint
        public let translation: CGSize
        public let delta: CGSize
        public let velocity: CGVector
        public let timestamp: TimeInterval
        public let lockedAxis: Axis?
        public let modifiers: EventModifiers
        package internal(set) var receivedAlignmentInput = false

        public func relativeVelocity(to target: CGPoint, from current: CGPoint) -> CGVector {
            CGVector(dx: Motion.relativeVelocity(gestureVelocity: velocity.dx, from: current.x, to: target.x), dy: Motion.relativeVelocity(gestureVelocity: velocity.dy, from: current.y, to: target.y))
        }
    }

    public enum Event: Equatable, Sendable {
        case began(location: CGPoint, timestamp: TimeInterval, modifiers: EventModifiers = [])
        case changed(location: CGPoint, timestamp: TimeInterval, velocity: CGVector? = nil, modifiers: EventModifiers = [])
        case ended(location: CGPoint, timestamp: TimeInterval, velocity: CGVector? = nil, modifiers: EventModifiers = [])
        case cancelled

        @MainActor init?(_ event: NSEvent, for button: MouseButton, location: CGPoint?, since timestamp: TimeInterval, mouseNumber: Int64?, drag: Drag? = nil, window: NSWindow? = nil) {
            let matches = event.timestamp.isFinite && event.timestamp >= timestamp && event.continues(mouseNumber)
            let modifiers = EventModifiers(appKitFlags: event.modifierFlags)
            switch (MouseButton.Change(event), location) {
            case _ where event.type == .flagsChanged:
                switch drag?.latest {
                case let previous?
                where drag?.phase == .active && (event.window == nil || event.window === window) && event.timestamp.isFinite && event.timestamp >= previous.timestamp && modifiers != previous.modifiers:
                    self = .changed(location: previous.location, timestamp: event.timestamp, velocity: .zero, modifiers: modifiers)
                case .some, nil: return nil
                }
            case (.button(button, .dragged), let point?) where matches: self = .changed(location: point, timestamp: event.timestamp, modifiers: modifiers)
            case (.button(button, .up), _) where matches: self = location.map { .ended(location: $0, timestamp: event.timestamp, modifiers: modifiers) } ?? .cancelled
            case (.cancelled, _) where event.timestamp >= timestamp: self = .cancelled
            default: return nil
            }
        }
    }

    public struct Transition: Equatable, Sendable {
        public let phase: Phase
        public let sample: Sample?
    }

    public let configuration: Configuration
    public let phase: Phase
    private let latest: Sample?
    private let velocityEstimator: VelocityEstimator<CGPoint.AnimatableData>

    public init(configuration: Configuration = .init()) { self.init(configuration: configuration, phase: .idle, latest: nil, velocityEstimator: .init()) }

    public var startLocation: CGPoint? { latest?.startLocation }
    public var location: CGPoint? { latest?.location }
    public var lockedAxis: Axis? { latest?.lockedAxis }
    public var velocity: CGVector { phase == .cancelled ? .zero : latest?.velocity ?? .zero }
    public var modifiers: EventModifiers { latest?.modifiers ?? [] }

    // --- [INPUT]

    public mutating func receive(_ event: Event) -> Transition? {
        let (transition, next) = evaluating(event)
        self = next
        return transition
    }

    enum Step: Equatable, Sendable {
        case transition(Transition)
        case click
    }

    mutating func receive(_ contact: Contact?, at location: CGPoint? = nil, ending: Bool) -> [Step] {
        func aligned(_ transition: Transition?) -> Transition? {
            var sample = transition?.sample
            sample?.receivedAlignmentInput = contact?.receivedAlignmentInput == true
            return transition.map { Transition(phase: $0.phase, sample: sample) }
        }
        let place = location ?? contact?.location ?? .zero
        let began = phase == .idle ? contact.flatMap { receive(.began(location: $0.start, timestamp: $0.timestamp - $0.duration, modifiers: $0.modifiers)) } : nil
        let travels = began != nil || phase == .pending || !ending ? contact : nil
        let moved = travels.flatMap { receive(.changed(location: place, timestamp: $0.timestamp, velocity: $0.velocity, modifiers: $0.modifiers)) }
        let isClick = ending && phase == .pending && contact != nil
        let last = contact.map { Event.ended(location: place, timestamp: $0.timestamp, velocity: $0.velocity, modifiers: $0.modifiers) } ?? .cancelled
        let end = ending || contact == nil ? receive(last) : nil
        self = ending || contact == nil ? Self(configuration: configuration) : self
        let finish: Step? = isClick ? .click : aligned(end).map(Step.transition)
        return [aligned(moved ?? began).map(Step.transition), finish].compactMap { $0 }
    }

    public mutating func reset() { self = Self(configuration: configuration) }

    // --- [EVALUATION]

    public func evaluating(_ event: Event) -> (transition: Transition?, next: Self) {
        switch (phase, event) {
        case (_, .began(let point, let timestamp, let modifiers)) where point.isFinite && timestamp.isFinite: begin(at: point, timestamp: timestamp, modifiers: modifiers)
        case (.pending, .ended), (.pending, .cancelled), (.active, .cancelled):
            (Transition(phase: .cancelled, sample: nil), Self(configuration: configuration, phase: .cancelled, latest: latest, velocityEstimator: .init()))
        case (.pending, .changed(let point, let timestamp, let velocity, let modifiers)), (.active, .changed(let point, let timestamp, let velocity, let modifiers)):
            step(to: point, timestamp: timestamp, providedVelocity: velocity, modifiers: modifiers, ending: false)
        case (.active, .ended(let point, let timestamp, let velocity, let modifiers)): step(to: point, timestamp: timestamp, providedVelocity: velocity, modifiers: modifiers, ending: true)
        case (_, .began), (.idle, .changed), (.idle, .ended), (.idle, .cancelled), (.ended, _), (.cancelled, _): (nil, self)
        }
    }

    private func begin(at point: CGPoint, timestamp: TimeInterval, modifiers: EventModifiers) -> (Transition, Self) {
        let phase: Phase = configuration.minimumDistance <= 0 ? .active : .pending
        let estimator = VelocityEstimator<CGPoint.AnimatableData>(.window()).recording(point, at: .seconds(timestamp))
        let sample = Sample(
            startLocation: point, location: point, translation: .zero, delta: .zero, velocity: .zero, timestamp: timestamp, lockedAxis: configuration.axisLock.fixedAxis, modifiers: modifiers)
        let next = Self(configuration: configuration, phase: phase, latest: sample, velocityEstimator: estimator)
        return (Transition(phase: phase, sample: phase == .active ? sample : nil), next)
    }

    private func step(to point: CGPoint, timestamp: TimeInterval, providedVelocity: CGVector?, modifiers: EventModifiers, ending: Bool) -> (Transition?, Self) {
        switch latest {
        case let previous? where point.isFinite && timestamp.isFinite && timestamp >= previous.timestamp:
            let start = previous.startLocation
            let movement = CGVector(dx: point.x - start.x, dy: point.y - start.y)
            let distance = hypot(movement.dx, movement.dy)
            let isStationary = previous.location == point && modifiers != previous.modifiers && providedVelocity == .zero
            let estimator = ending || isStationary ? velocityEstimator : velocityEstimator.recording(point, at: .seconds(timestamp))
            switch phase {
            case .pending where distance < configuration.minimumDistance:
                let sample = Sample(startLocation: start, location: start, translation: .zero, delta: .zero, velocity: .zero, timestamp: timestamp, lockedAxis: lockedAxis, modifiers: modifiers)
                return (nil, Self(configuration: configuration, phase: .pending, latest: sample, velocityEstimator: estimator))
            case .idle, .pending, .active, .ended, .cancelled:
                let nextPhase: Phase = ending ? .ended : .active
                let axis = resolveAxis(movement: movement, distance: distance)
                let displacement = Self.project(movement, axis: axis)
                let location = CGPoint(x: start.x + displacement.dx, y: start.y + displacement.dy)
                let supplied = providedVelocity.flatMap { provided in provided.dx.isFinite && provided.dy.isFinite ? provided : nil }
                let rawVelocity = supplied ?? (ending ? velocityEstimator.velocity(releasedAt: point, time: .seconds(timestamp)) ?? .zero : estimator.velocity)
                let sample = Sample(
                    startLocation: start, location: location, translation: CGSize(width: location.x - start.x, height: location.y - start.y),
                    delta: CGSize(width: location.x - previous.location.x, height: location.y - previous.location.y), velocity: Self.project(rawVelocity, axis: axis), timestamp: timestamp,
                    lockedAxis: axis, modifiers: modifiers)
                return (Transition(phase: nextPhase, sample: sample), Self(configuration: configuration, phase: nextPhase, latest: sample, velocityEstimator: estimator))
            }
        case .some, nil: return ending ? evaluating(.cancelled) : (nil, self)
        }
    }

    private func resolveAxis(movement: CGVector, distance: CGFloat) -> Axis? {
        switch configuration.axisLock {
        case .dominant(let threshold) where lockedAxis == nil && distance > 0 && distance >= (threshold.nonnegativeFinite ?? 0): abs(movement.dx) >= abs(movement.dy) ? .horizontal : .vertical
        case .free, .horizontal, .vertical, .dominant: lockedAxis
        }
    }

    private static func project(_ vector: CGVector, axis: Axis?) -> CGVector {
        switch axis {
        case .horizontal: CGVector(dx: vector.dx, dy: 0)
        case .vertical: CGVector(dx: 0, dy: vector.dy)
        case nil: vector
        }
    }
}

extension Drag {
    @MainActor public final class Session {
        public enum CoordinateMode: Equatable, Sendable {
            case viewLocal
            case window
            case screenQuartz
        }

        public enum ReleaseReason: Equatable, Sendable {
            case ended
            case cancelled
            case escapeKey
            case windowInvalidated
            case applicationResigned
        }

        @MainActor private final class Capture {
            weak var session: Session?
            weak var view: NSView?
            weak var window: NSWindow?
            let coordinateMode: CoordinateMode
            let mouseNumber: Int64?
            var interruption: ContactInterruption?
            let onTransition: @MainActor (Drag.Transition, ReleaseReason?) -> Void

            init(_ session: Session, event: NSEvent, view: NSView, window: NSWindow, coordinateMode: CoordinateMode, onTransition: @escaping @MainActor (Drag.Transition, ReleaseReason?) -> Void) {
                (self.session, self.view, self.window) = (session, view, window)
                (self.coordinateMode, mouseNumber, self.onTransition) = (coordinateMode, event.mouseNumber, onTransition)
                let modifiers: @MainActor (NSEvent) -> Void = { [weak self] event in self?.session?.receive(event) }
                let cancel: @MainActor (ReleaseReason) -> Bool = { [weak self] reason in self?.session?.dispatch(.cancelled, cancellation: reason) ?? false }
                interruption = ContactInterruption(in: window, since: event.timestamp, cancelsOnEscape: session.drag.configuration.cancelsOnEscape, onModifiers: modifiers, cancel: cancel)
            }

            func input(_ event: NSEvent, for drag: Drag, since timestamp: TimeInterval) -> (event: Event?, cancellation: ReleaseReason) {
                switch (view, window) {
                case (let view?, let window?) where (unsafe view.window) === window:
                    let update = Event(
                        event, for: drag.configuration.button, location: event.window === window ? Session.point(for: event, in: view, mode: coordinateMode) : nil, since: timestamp,
                        mouseNumber: mouseNumber, drag: drag, window: window)
                    return (update, .cancelled)
                default: return (.cancelled, .windowInvalidated)
                }
            }
        }

        public private(set) var drag: Drag
        public private(set) var startTimestamp: TimeInterval = 0

        private var capture: Capture?

        public init(configuration: Configuration = .init()) { drag = Drag(configuration: configuration) }

        public var isActive: Bool { capture != nil }
        public var mouseNumber: Int64? { capture?.mouseNumber }

        @discardableResult public func begin(
            with event: NSEvent, in view: NSView, coordinateMode: CoordinateMode = .screenQuartz, onTransition: @escaping @MainActor (Drag.Transition, ReleaseReason?) -> Void
        ) -> Bool {
            let isPress = MouseButton.Change(event) == .button(drag.configuration.button, .down) && event.window === (unsafe view.window) && event.timestamp.isFinite
            let point = isPress ? Self.point(for: event, in: view, mode: coordinateMode) : nil
            let start = point.flatMap { point in
                cancel()
                return event.window.map { (point, $0) }
            }
            switch start {
            case (let point, let window)? where capture == nil && (unsafe view.window) === window && !window.isBlockedByModalInput:
                capture = Capture(self, event: event, view: view, window: window, coordinateMode: coordinateMode, onTransition: onTransition)
                startTimestamp = event.timestamp
                return dispatch(.began(location: point, timestamp: event.timestamp, modifiers: EventModifiers(appKitFlags: event.modifierFlags)))
            default: return false
            }
        }

        @discardableResult public func receive(_ event: NSEvent) -> Bool {
            capture.map { active in
                let (update, cancellation) = active.input(event, for: drag, since: startTimestamp)
                let changed =
                    switch (drag.phase, update) {
                    case (.pending, .ended(let location, let time, let velocity, let modifiers)): dispatch(.changed(location: location, timestamp: time, velocity: velocity, modifiers: modifiers))
                    case (.pending, .began), (.pending, .changed), (.pending, .cancelled), (.pending, nil), (.active, _), (.idle, _), (.ended, _), (.cancelled, _): false
                    }
                return capture === active ? update.map { dispatch($0, cancellation: cancellation) } ?? false : changed
            } ?? false
        }

        public func cancel(reason: ReleaseReason = .cancelled) { dispatch(.cancelled, cancellation: reason) }

        private static func point(for event: NSEvent, in view: NSView, mode: CoordinateMode) -> CGPoint? {
            let point: CGPoint? =
                switch mode {
                case .viewLocal: view.convert(event.locationInWindow, from: nil)
                case .window: event.locationInWindow
                case .screenQuartz: event.cgEvent?.location
                }
            return point.flatMap { candidate in candidate.isFinite ? candidate : nil }
        }

        @discardableResult private func dispatch(_ event: Event, cancellation: ReleaseReason = .cancelled) -> Bool {
            let transition = capture.flatMap { _ in drag.receive(event) }
            let reason: ReleaseReason? =
                switch transition?.phase {
                case .ended: .ended
                case .cancelled: cancellation
                case .idle, .pending, .active, nil: nil
                }
            let report = capture?.onTransition
            let retired = reason.flatMap { _ in capture.take() }
            retired?.session = nil
            retired?.interruption = nil
            drag = retired == nil ? drag : Drag(configuration: drag.configuration)
            return transition.map { transition in
                report?(transition, reason)
                return true
            } ?? false
        }
    }
}

@MainActor private final class PointerDragTracker {
    var size = CGSize.zero
    var drag = Drag()
    var press: Contact?
    let surface = SurfaceInteractionSource()
}

private struct PointerDragModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    let configuration: Drag.Configuration
    let coordinateSpace: Space
    let isEnabled: Bool
    let shouldBegin: (@MainActor (Contact) -> Bool)?
    let onClick: (@MainActor (Contact) -> Void)?
    let onTransition: @MainActor (Drag.Transition) -> Void

    @Environment(\.surfaceInteractionChannel) private var channel

    @State private var tracker = PointerDragTracker()

    private var followsOwnMovement: Bool { coordinateSpace.coordinateSpace == .local && !configuration.scrollsAtEdges }

    func body(content: Content) -> some View {
        var recognized = configuration
        recognized.minimumDistance = onClick == nil ? configuration.minimumDistance : 0
        return content.onGeometryChange(for: CGSize.self, of: \.size.finiteOrZero) { tracker.size = $0 }.modifier(
            ContactModifier(
                rule: configuration.rule, drag: recognized, space: coordinateSpace, isEnabled: isEnabled,
                shouldBegin: { contact in
                    let accepts = shouldBegin?(contact) != false
                    tracker.press = accepts ? contact : nil
                    return accepts
                }, changed: { contact in receive(contact, isEnding: false) }, ended: { contact in receive(contact, isEnding: true) }))
    }

    private func start() -> Drag {
        var tracked = configuration
        tracked.minimumDistance = onClick == nil ? 0 : configuration.minimumDistance
        return Drag(configuration: tracked)
    }

    private func receive(_ contact: Contact?, isEnding: Bool) {
        let place = followsOwnMovement ? contact.map { CGPoint(x: $0.start.x + $0.translation.width, y: $0.start.y + $0.translation.height) } : nil
        tracker.drag = tracker.drag.phase == .idle ? start() : tracker.drag
        let steps = tracker.drag.receive(contact, at: place, ending: isEnding)
        let isInside = contact.map { CGRect(origin: .zero, size: tracker.size).contains($0.localLocation) } == true
        let held: SurfaceInteraction.Phase = tracker.drag.phase == .active ? .dragging : .pressed
        let shown = contact.map { SurfaceInteraction(phase: held, normalizedLocation: $0.localLocation.normalized(in: tracker.size), velocity: $0.velocity) }
        tracker.surface.show(isEnding ? nil : shown, on: channel)
        let press = isEnding ? tracker.press.take() : nil
        steps.forEach { step in
            switch step {
            case .transition(let transition): onTransition(transition)
            case .click:
                switch (onClick, press) {
                case (let click?, let press?) where isInside: click(press)
                case (.some, .some), (nil, _), (_, nil): onTransition(.init(phase: .cancelled, sample: nil))
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func pointerDrag(
        _ configuration: Drag.Configuration = .init(), coordinateSpace: some CoordinateSpaceProtocol = .local, isEnabled: Bool = true, shouldBegin: (@MainActor (Contact) -> Bool)? = nil,
        onClick: (@MainActor (_ press: Contact) -> Void)? = nil, onTransition: @escaping @MainActor (Drag.Transition) -> Void
    ) -> some View {
        modifier(PointerDragModifier(configuration: configuration, coordinateSpace: coordinateSpace, isEnabled: isEnabled, shouldBegin: shouldBegin, onClick: onClick, onTransition: onTransition))
    }
}
