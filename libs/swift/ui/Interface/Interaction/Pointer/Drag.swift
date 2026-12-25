public import AppKit
internal import CoreGraphics
internal import Desktop
public import Foundation
public import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct Drag: Equatable, Sendable {
    public enum Phase: Equatable, Hashable, Sendable {
        case idle
        case pending
        case active
        case ended
        case cancelled
    }

    public enum AxisLock: Equatable, Hashable, Sendable {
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

    public struct Configuration: Equatable, Sendable {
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

        public func relativeVelocity(to target: CGPoint, from current: CGPoint) -> CGVector {
            CGVector(dx: Motion.relativeVelocity(gestureVelocity: velocity.dx, from: current.x, to: target.x), dy: Motion.relativeVelocity(gestureVelocity: velocity.dy, from: current.y, to: target.y))
        }
    }

    public enum Event: Equatable, Sendable {
        case began(location: CGPoint, timestamp: TimeInterval, modifiers: EventModifiers = [])
        case changed(location: CGPoint, timestamp: TimeInterval, velocity: CGVector? = nil, modifiers: EventModifiers = [])
        case ended(location: CGPoint, timestamp: TimeInterval, velocity: CGVector? = nil, modifiers: EventModifiers = [])
        case cancelled

        @MainActor init?(_ event: NSEvent, for button: MouseButton, location: CGPoint?, since timestamp: TimeInterval, mouseNumber: Int64?) {
            let number = event.cgEvent?.getIntegerValueField(.mouseEventNumber)
            let matches = event.timestamp.isFinite && event.timestamp >= timestamp && (mouseNumber == nil || number == nil || number == mouseNumber)
            let modifiers = EventModifiers(appKitFlags: event.modifierFlags)
            switch (MouseButton.Change(event), location) {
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
    private let velocityEstimator: VelocityEstimator

    public init(configuration: Configuration = .init()) { self.init(configuration: configuration, phase: .idle, latest: nil, velocityEstimator: .init()) }

    private init(configuration: Configuration, phase: Phase, latest: Sample?, velocityEstimator: VelocityEstimator) {
        self.configuration = configuration
        self.phase = phase
        self.latest = latest
        self.velocityEstimator = velocityEstimator
    }

    public var startLocation: CGPoint? { latest?.startLocation }
    public var location: CGPoint? { latest?.location }
    public var lockedAxis: Axis? { latest?.lockedAxis }
    public var velocity: CGVector { phase == .cancelled ? .zero : latest?.velocity ?? .zero }
    public var modifiers: EventModifiers { latest?.modifiers ?? [] }

    public mutating func receive(_ event: Event) -> Transition? { receive(event, hasRecognized: false) }

    fileprivate mutating func receive(_ event: Event, hasRecognized: Bool) -> Transition? {
        let (transition, next) = evaluating(event, hasRecognized: hasRecognized)
        self = next
        return transition
    }

    public mutating func reset() { self = Self(configuration: configuration) }

    public func evaluating(_ event: Event) -> (transition: Transition?, next: Self) { evaluating(event, hasRecognized: false) }

    private func evaluating(_ event: Event, hasRecognized: Bool) -> (transition: Transition?, next: Self) {
        switch (phase, event) {
        case (_, .began(let point, let timestamp, let modifiers)) where point.isFinite && timestamp.isFinite: begin(at: point, timestamp: timestamp, modifiers: modifiers)
        case (.pending, .ended), (.pending, .cancelled), (.active, .cancelled):
            (Transition(phase: .cancelled, sample: nil), Self(configuration: configuration, phase: .cancelled, latest: latest, velocityEstimator: .init()))
        case (.pending, .changed(let point, let timestamp, let velocity, let modifiers)), (.active, .changed(let point, let timestamp, let velocity, let modifiers)):
            step(to: point, timestamp: timestamp, providedVelocity: velocity, modifiers: modifiers, ending: false, hasRecognized: hasRecognized)
        case (.active, .ended(let point, let timestamp, let velocity, let modifiers)):
            step(to: point, timestamp: timestamp, providedVelocity: velocity, modifiers: modifiers, ending: true, hasRecognized: hasRecognized)
        default: (nil, self)
        }
    }

    private func begin(at point: CGPoint, timestamp: TimeInterval, modifiers: EventModifiers) -> (Transition, Self) {
        let phase: Phase = configuration.minimumDistance <= 0 ? .active : .pending
        let estimator = VelocityEstimator().recording(point, at: timestamp)
        let sample = Sample(
            startLocation: point, location: point, translation: .zero, delta: .zero, velocity: .zero, timestamp: timestamp, lockedAxis: configuration.axisLock.fixedAxis, modifiers: modifiers)
        let next = Self(configuration: configuration, phase: phase, latest: sample, velocityEstimator: estimator)
        return (Transition(phase: phase, sample: phase == .active ? sample : nil), next)
    }

    private func step(to point: CGPoint, timestamp: TimeInterval, providedVelocity: CGVector?, modifiers: EventModifiers, ending: Bool, hasRecognized: Bool) -> (Transition?, Self) {
        switch latest {
        case let previous? where point.isFinite && timestamp.isFinite && timestamp >= previous.timestamp:
            let start = previous.startLocation
            let movement = CGVector(dx: point.x - start.x, dy: point.y - start.y)
            let distance = hypot(movement.dx, movement.dy)
            let estimator = velocityEstimator.recording(point, at: timestamp)
            let nextPhase: Phase =
                switch (phase, ending) {
                case (.pending, _) where !hasRecognized && distance < configuration.minimumDistance: .pending
                case (_, true): .ended
                default: .active
                }
            let axis = nextPhase == .pending ? lockedAxis : resolveAxis(movement: movement, distance: distance)
            let displacement = Self.project(movement, axis: axis)
            let location = nextPhase == .pending ? start : CGPoint(x: start.x + displacement.dx, y: start.y + displacement.dy)
            let rawVelocity = providedVelocity.flatMap { provided in provided.dx.isFinite && provided.dy.isFinite ? provided : nil } ?? estimator.velocity
            let sample = Sample(
                startLocation: start, location: location, translation: CGSize(width: location.x - start.x, height: location.y - start.y),
                delta: CGSize(width: location.x - previous.location.x, height: location.y - previous.location.y), velocity: nextPhase == .pending ? .zero : Self.project(rawVelocity, axis: axis),
                timestamp: timestamp, lockedAxis: axis, modifiers: modifiers)
            return (nextPhase == .pending ? nil : Transition(phase: nextPhase, sample: sample), Self(configuration: configuration, phase: nextPhase, latest: sample, velocityEstimator: estimator))
        default: return ending ? evaluating(.cancelled) : (nil, self)
        }
    }

    private func resolveAxis(movement: CGVector, distance: CGFloat) -> Axis? {
        switch (lockedAxis, configuration.axisLock) {
        case (let axis?, _): axis
        case (nil, .free): nil
        case (nil, .horizontal): .horizontal
        case (nil, .vertical): .vertical
        case (nil, .dominant(let threshold)) where distance > 0 && distance >= (threshold.isFinite ? max(0, threshold) : 0): abs(movement.dx) >= abs(movement.dy) ? .horizontal : .vertical
        case (nil, .dominant): nil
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

        private struct Capture {
            weak var view: NSView?
            weak var window: NSWindow?
            let coordinateMode: CoordinateMode
            let mouseNumber: Int64?
            let onTransition: @MainActor (Drag.Transition, ReleaseReason?) -> Void
        }

        public private(set) var drag: Drag
        public private(set) var startTimestamp: TimeInterval = 0

        private var capture: Capture?
        private var interruption: ContactInterruption?

        public init(configuration: Configuration = .init()) { drag = Drag(configuration: configuration) }

        public var isActive: Bool { capture != nil }
        public var mouseNumber: Int64? { capture?.mouseNumber }

        @discardableResult public func begin(
            with event: NSEvent, in view: NSView, coordinateMode: CoordinateMode = .screenQuartz, onTransition: @escaping @MainActor (Drag.Transition, ReleaseReason?) -> Void
        ) -> Bool {
            switch (MouseButton.Change(event), event.window) {
            case (.button(let button, .down), let window?) where button == drag.configuration.button && window === (unsafe view.window) && event.timestamp.isFinite:
                return point(for: event, in: view, mode: coordinateMode).map { point in
                    cancel(reason: .cancelled)
                    switch capture {
                    case nil:
                        capture = Capture(view: view, window: window, coordinateMode: coordinateMode, mouseNumber: event.cgEvent?.getIntegerValueField(.mouseEventNumber), onTransition: onTransition)
                        startTimestamp = event.timestamp
                        interruption = ContactInterruption(in: window, since: event.timestamp, cancelsOnEscape: drag.configuration.cancelsOnEscape) { [weak self] reason in
                            switch self {
                            case let session? where session.isActive:
                                session.cancel(reason: reason)
                                return true
                            default: return false
                            }
                        }
                        switch drag.receive(.began(location: point, timestamp: event.timestamp, modifiers: EventModifiers(appKitFlags: event.modifierFlags))) {
                        case let transition?: onTransition(transition, nil)
                        case nil: break
                        }
                        return true
                    case .some: return false
                    }
                } ?? false
            default: return false
            }
        }

        @discardableResult public func receive(_ event: NSEvent) -> Bool {
            switch (capture, capture?.view, capture?.window) {
            case (let capture?, let view?, let window?) where window === event.window && window === (unsafe view.window):
                let update = Event(event, for: drag.configuration.button, location: point(for: event, in: view, mode: capture.coordinateMode), since: startTimestamp, mouseNumber: capture.mouseNumber)
                return update.flatMap { drag.receive($0) }.map { transition in
                    let reason: ReleaseReason? =
                        switch transition.phase {
                        case .ended: .ended
                        case .cancelled: .cancelled
                        case .active, .idle, .pending: nil
                        }
                    reason.map { _ in teardown() }
                    capture.onTransition(transition, reason)
                    return true
                } ?? false
            default: return false
            }
        }

        private func point(for event: NSEvent, in view: NSView, mode: CoordinateMode) -> CGPoint? {
            let point: CGPoint? =
                switch mode {
                case .viewLocal: view.convert(event.locationInWindow, from: nil)
                case .window: event.locationInWindow
                case .screenQuartz: event.cgEvent?.location
                }
            return point.flatMap { candidate in candidate.isFinite ? candidate : nil }
        }

        public func cancel(reason: ReleaseReason = .cancelled) {
            switch capture {
            case let capture?:
                let transition = drag.receive(.cancelled)
                teardown()
                switch transition {
                case let transition?: capture.onTransition(transition, reason)
                case nil: break
                }
            case nil: break
            }
        }

        private func teardown() {
            capture = nil
            interruption = nil
            drag.reset()
        }
    }
}

private struct PointerDragModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    @MainActor private final class Tracker {
        var boundsSize: CGSize = .zero
        private var drag = Drag()
        private weak var activeChannel: SurfaceInteractionChannel?
        private let source = UUID()

        isolated deinit { activeChannel?.update(nil, from: source) }

        func receive(_ contact: Contact, isLast: Bool, configuration: Drag.Configuration, isLocal: Bool, channel: SurfaceInteractionChannel?, onTransition: @MainActor (Drag.Transition) -> Void) {
            func emit(_ event: Drag.Event) {
                switch drag.receive(event, hasRecognized: true) {
                case let transition?: report(transition, at: contact.localLocation, channel: channel, onTransition: onTransition)
                case nil: ()
                }
            }
            switch drag.phase {
            case .idle, .cancelled, .ended:
                drag = Drag(configuration: configuration)
                emit(.began(location: contact.start, timestamp: contact.timestamp - contact.duration, modifiers: contact.modifiers))
            case .pending, .active: ()
            }
            let location = isLocal ? CGPoint(x: contact.start.x + contact.translation.width, y: contact.start.y + contact.translation.height) : contact.location
            switch (isLast, contact.duration > 0) {
            case (true, _): emit(.ended(location: location, timestamp: contact.timestamp, modifiers: contact.modifiers))
            case (false, true): emit(.changed(location: location, timestamp: contact.timestamp, modifiers: contact.modifiers))
            case (false, false): ()
            }
        }

        func cancel(onTransition: @MainActor (Drag.Transition) -> Void) {
            let transition = drag.receive(.cancelled)
            drag.reset()
            switch transition {
            case let transition?: report(transition, at: nil, channel: nil, onTransition: onTransition)
            case nil: ()
            }
        }

        private func report(_ transition: Drag.Transition, at location: CGPoint?, channel: SurfaceInteractionChannel?, onTransition: @MainActor (Drag.Transition) -> Void) {
            let contribution: SurfaceInteraction? =
                switch (transition.phase, transition.sample, location) {
                case (.active, let sample?, let location?): SurfaceInteraction(phase: .dragging, normalizedLocation: location.normalized(in: boundsSize), velocity: sample.velocity)
                default: nil
                }
            let destination = contribution == nil ? nil : channel
            switch activeChannel {
            case let previous? where previous !== destination: previous.update(nil, from: source)
            case .some, nil: ()
            }
            activeChannel = destination
            destination?.update(contribution, from: source)
            onTransition(transition)
        }
    }

    let configuration: Drag.Configuration
    let coordinateSpace: Space
    let isEnabled: Bool
    let shouldBegin: (@MainActor (CGPoint) -> Bool)?
    let onTransition: @MainActor (Drag.Transition) -> Void

    @Environment(\.surfaceInteractionChannel) private var channel
    @State private var tracker = Tracker()

    func body(content: Content) -> some View {
        content.background {
            channel.map { _ in
                Color.clear.onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size.finiteOrZero
                } action: { size in
                    tracker.boundsSize = size
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }.modifier(
            ContactModifier(
                rule: configuration.rule, drag: configuration, space: coordinateSpace, isEnabled: isEnabled, shouldBegin: { contact in shouldBegin?(contact.start) ?? true },
                changed: { contact in receive(contact, isLast: false) },
                ended: { contact in
                    switch contact {
                    case let contact?: receive(contact, isLast: true)
                    case nil: tracker.cancel(onTransition: onTransition)
                    }
                }))
    }

    private var followsOwnMovement: Bool {
        switch coordinateSpace.coordinateSpace {
        case .local: !configuration.scrollsAtEdges
        default: false
        }
    }

    private func receive(_ contact: Contact, isLast: Bool) {
        tracker.receive(contact, isLast: isLast, configuration: configuration, isLocal: followsOwnMovement, channel: channel, onTransition: onTransition)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func pointerDrag(
        _ configuration: Drag.Configuration = .init(), coordinateSpace: some CoordinateSpaceProtocol = .local, isEnabled: Bool = true, shouldBegin: (@MainActor (CGPoint) -> Bool)? = nil,
        onTransition: @escaping @MainActor (Drag.Transition) -> Void
    ) -> some View { modifier(PointerDragModifier(configuration: configuration, coordinateSpace: coordinateSpace, isEnabled: isEnabled, shouldBegin: shouldBegin, onTransition: onTransition)) }
}
