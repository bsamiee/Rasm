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

        public init(
            minimumDistance: CGFloat = 2, axisLock: AxisLock = .free, button: MouseButton = .left, isCancellableByScrollGesture: Bool = true, cancelsOnEscape: Bool = true,
            allowsSimultaneousRecognition: Bool = false
        ) {
            self.minimumDistance = minimumDistance.isFinite ? max(0, minimumDistance) : 2
            self.axisLock = axisLock
            self.button = button
            self.isCancellableByScrollGesture = isCancellableByScrollGesture
            self.cancelsOnEscape = cancelsOnEscape
            self.allowsSimultaneousRecognition = allowsSimultaneousRecognition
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
    private let velocityFilter: PointerVelocityFilter

    public init(configuration: Configuration = .init()) { self.init(configuration: configuration, phase: .idle, latest: nil, velocityFilter: .init()) }

    private init(configuration: Configuration, phase: Phase, latest: Sample?, velocityFilter: PointerVelocityFilter) {
        self.configuration = configuration
        self.phase = phase
        self.latest = latest
        self.velocityFilter = velocityFilter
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
            (Transition(phase: .cancelled, sample: nil), Self(configuration: configuration, phase: .cancelled, latest: latest, velocityFilter: .init()))
        case (.pending, .changed(let point, let timestamp, let velocity, let modifiers)), (.active, .changed(let point, let timestamp, let velocity, let modifiers)):
            step(to: point, timestamp: timestamp, providedVelocity: velocity, modifiers: modifiers, ending: false, hasRecognized: hasRecognized)
        case (.active, .ended(let point, let timestamp, let velocity, let modifiers)):
            step(to: point, timestamp: timestamp, providedVelocity: velocity, modifiers: modifiers, ending: true, hasRecognized: hasRecognized)
        default: (nil, self)
        }
    }

    private func begin(at point: CGPoint, timestamp: TimeInterval, modifiers: EventModifiers) -> (Transition, Self) {
        let phase: Phase = configuration.minimumDistance <= 0 ? .active : .pending
        let filter = PointerVelocityFilter().advancing(to: point, timestamp: timestamp)
        let sample = Sample(
            startLocation: point, location: point, translation: .zero, delta: .zero, velocity: .zero, timestamp: timestamp, lockedAxis: configuration.axisLock.fixedAxis, modifiers: modifiers)
        let next = Self(configuration: configuration, phase: phase, latest: sample, velocityFilter: filter)
        return (Transition(phase: phase, sample: phase == .active ? sample : nil), next)
    }

    private func step(to point: CGPoint, timestamp: TimeInterval, providedVelocity: CGVector?, modifiers: EventModifiers, ending: Bool, hasRecognized: Bool) -> (Transition?, Self) {
        switch latest {
        case let previous? where point.isFinite && timestamp.isFinite && timestamp >= previous.timestamp:
            let start = previous.startLocation
            let movement = CGVector(dx: point.x - start.x, dy: point.y - start.y)
            let distance = hypot(movement.dx, movement.dy)
            let filter = velocityFilter.advancing(to: point, timestamp: timestamp)
            let nextPhase: Phase =
                switch (phase, ending) {
                case (.pending, _) where !hasRecognized && distance < configuration.minimumDistance: .pending
                case (_, true): .ended
                default: .active
                }
            let axis = nextPhase == .pending ? lockedAxis : resolveAxis(movement: movement, distance: distance)
            let displacement = Self.project(movement, axis: axis)
            let location = nextPhase == .pending ? start : CGPoint(x: start.x + displacement.dx, y: start.y + displacement.dy)
            let rawVelocity = providedVelocity.flatMap { provided in provided.dx.isFinite && provided.dy.isFinite ? provided : nil } ?? filter.velocity
            let sample = Sample(
                startLocation: start, location: location, translation: CGSize(width: location.x - start.x, height: location.y - start.y),
                delta: CGSize(width: location.x - previous.location.x, height: location.y - previous.location.y), velocity: nextPhase == .pending ? .zero : Self.project(rawVelocity, axis: axis),
                timestamp: timestamp, lockedAxis: axis, modifiers: modifiers)
            return (nextPhase == .pending ? nil : Transition(phase: nextPhase, sample: sample), Self(configuration: configuration, phase: nextPhase, latest: sample, velocityFilter: filter))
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
        private var interruption: DragInterruption?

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
                        interruption = DragInterruption(in: window, since: event.timestamp, cancelsOnEscape: drag.configuration.cancelsOnEscape) { [weak self] reason in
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

@MainActor private struct DragInterruption {
    private let window: WindowObservation
    private let escape: EventMonitor?

    init(in window: NSWindow, since timestamp: TimeInterval, cancelsOnEscape: Bool, cancel: @escaping @MainActor (Drag.Session.ReleaseReason) -> Bool) {
        self.window = WindowObservation(
            for: window,
            onInterruption: { interruption in
                switch interruption {
                case .application: _ = cancel(.applicationResigned)
                case .window, .visibility, .display: _ = cancel(.windowInvalidated)
                }
            })
        escape = cancelsOnEscape ? EventMonitor.escape(in: window, since: timestamp) { cancel(.escapeKey) } : nil
    }
}

enum DragPress: CaseIterable, Sendable {
    case absent
    case held
    case foreign

    func next(from state: NSGestureRecognizer.State, on phase: MouseButton.Phase, isOwn: Bool, hasCrossed: Bool) -> NSGestureRecognizer.State? {
        switch (state, phase, isOwn, self) {
        case (.possible, .down, true, .absent) where hasCrossed, (.possible, .dragged, true, .held) where hasCrossed: .began
        case (.began, .dragged, true, .held), (.changed, .dragged, true, .held): .changed
        case (.began, .up, true, .held), (.changed, .up, true, .held): .ended
        case (.began, .up, true, _), (.changed, .up, true, _): .cancelled
        case (.possible, .up, true, _), (.possible, .up, false, .absent): .failed
        default: nil
        }
    }
}

@MainActor private final class DragPanRecognizer: NSGestureRecognizer {
    var minimumDistance: CGFloat = 2
    var button: MouseButton = .left
    var cancelsOnEscape = true
    var recognizesSimultaneously = false
    private(set) var startEvent: NSEvent?
    private(set) var activationEvent: NSEvent?
    private(set) var currentEvent: NSEvent?
    private var interruption: DragInterruption?

    isolated deinit { interruption = nil }

    override func location(in view: NSView?) -> NSPoint { currentEvent.map { sample in view?.convert(sample.locationInWindow, from: nil) ?? sample.locationInWindow } ?? super.location(in: view) }

    func project<Result>(_ event: NSEvent, using projection: () -> Result) -> Result {
        let previous = currentEvent
        currentEvent = event
        defer { currentEvent = previous }
        return projection()
    }

    override func canPrevent(_ other: NSGestureRecognizer) -> Bool { !recognizesSimultaneously && super.canPrevent(other) }

    override func canBePrevented(by other: NSGestureRecognizer) -> Bool { !recognizesSimultaneously && super.canBePrevented(by: other) }

    override func reset() {
        super.reset()
        startEvent = nil
        activationEvent = nil
        currentEvent = nil
        interruption = nil
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        receive(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        super.rightMouseDown(with: event)
        receive(event)
    }

    override func otherMouseDown(with event: NSEvent) {
        super.otherMouseDown(with: event)
        receive(event)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        receive(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        super.rightMouseDragged(with: event)
        receive(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        super.otherMouseDragged(with: event)
        receive(event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        receive(event)
    }

    override func rightMouseUp(with event: NSEvent) {
        super.rightMouseUp(with: event)
        receive(event)
    }

    override func otherMouseUp(with event: NSEvent) {
        super.otherMouseUp(with: event)
        receive(event)
    }

    override func mouseCancelled(with event: NSEvent) {
        super.mouseCancelled(with: event)
        invalidateGesture()
    }

    @discardableResult private func invalidateGesture() -> Bool {
        switch state {
        case .began, .changed:
            state = .cancelled
            return true
        case .possible:
            state = .failed
            return true
        default: return false
        }
    }

    private func receive(_ event: NSEvent) {
        let isReadable = event.timestamp.isFinite && event.locationInWindow.isFinite
        let press: DragPress = startEvent.map { start in isReadable && start.window === event.window && event.timestamp >= start.timestamp ? .held : .foreign } ?? .absent
        switch (MouseButton.Change(event), press, event.window) {
        case (.button(button, .down), .absent, let window?) where state == .possible && isReadable:
            startEvent = event
            currentEvent = event
            interruption = DragInterruption(in: window, since: event.timestamp, cancelsOnEscape: cancelsOnEscape) { [weak self] _ in self?.invalidateGesture() ?? false }
            advance(event, phase: .down, isOwn: true, press: press)
        case (.button(button, .down), .absent, _): ()
        case (.button(let changed, let phase), _, _): advance(event, phase: phase, isOwn: changed == button, press: press)
        case (.cancelled, _, _), (nil, _, _): ()
        }
    }

    private func advance(_ event: NSEvent, phase: MouseButton.Phase, isOwn: Bool, press: DragPress) {
        let travel = startEvent.map { start in hypot(event.locationInWindow.x - start.locationInWindow.x, event.locationInWindow.y - start.locationInWindow.y) } ?? 0
        switch press.next(from: state, on: phase, isOwn: isOwn, hasCrossed: travel >= minimumDistance) {
        case let next?:
            activationEvent = next == .began ? event : activationEvent
            currentEvent = next == .failed || next == .cancelled ? currentEvent : event
            state = next
        case nil: ()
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

        func handleRecognizer(
            _ recognizer: DragPanRecognizer, configuration: Drag.Configuration, coordinateSpace: Space, converter: NSGestureRecognizerRepresentableCoordinateSpaceConverter,
            channel: SurfaceInteractionChannel?, onTransition: @MainActor (Drag.Transition) -> Void
        ) {
            switch (recognizer.state, recognizer.startEvent, recognizer.currentEvent) {
            case (let state, let start?, let event?) where state == .began || state == .changed || state == .ended:
                let current = converter.location(in: coordinateSpace)
                let local = converter.localLocation
                let projectedStart = recognizer.project(start) { converter.location(in: coordinateSpace) }
                switch drag.phase {
                case .idle, .cancelled, .ended:
                    drag = Drag(configuration: configuration)
                    let began = drag.receive(.began(location: projectedStart, timestamp: start.timestamp, modifiers: EventModifiers(appKitFlags: start.modifierFlags)))
                    let localStart = recognizer.project(start) { converter.localLocation }
                    switch began {
                    case let transition?: emit(transition, location: localStart, channel: channel, onTransition: onTransition)
                    case nil: break
                    }
                case .pending, .active: break
                }
                let origin = drag.startLocation ?? projectedStart
                let coordinate = coordinateSpace.coordinateSpace
                func point(_ projected: CGPoint) -> CGPoint {
                    switch coordinate {
                    case .local: CGPoint(x: origin.x + (projected.x - projectedStart.x), y: origin.y + (projected.y - projectedStart.y))
                    default: projected
                    }
                }

                let activation: NSEvent? =
                    switch (state, drag.phase, recognizer.activationEvent) {
                    case (.ended, .pending, let activation?): activation
                    default: nil
                    }
                switch activation {
                case let activation?:
                    let (projected, local) = recognizer.project(activation) { (converter.location(in: coordinateSpace), converter.localLocation) }
                    let update = Drag.Event.changed(location: point(projected), timestamp: activation.timestamp, modifiers: EventModifiers(appKitFlags: activation.modifierFlags))
                    switch drag.receive(update, hasRecognized: true) {
                    case let transition?: emit(transition, location: local, channel: channel, onTransition: onTransition)
                    case nil: break
                    }
                case nil: break
                }
                let location = point(current)
                let modifiers = EventModifiers(appKitFlags: event.modifierFlags)
                let update: Drag.Event? =
                    switch (state, event === start) {
                    case (.ended, _): .ended(location: location, timestamp: event.timestamp, modifiers: modifiers)
                    case (.began, false), (.changed, false): .changed(location: location, timestamp: event.timestamp, modifiers: modifiers)
                    default: nil
                    }
                switch update.flatMap({ drag.receive($0, hasRecognized: true) }) {
                case let transition?: emit(transition, location: local, channel: channel, onTransition: onTransition)
                case nil: break
                }
            case (.cancelled, _, _), (.failed, _, _): cancel(onTransition: onTransition)
            default: break
            }
        }

        func cancel(onTransition: @MainActor (Drag.Transition) -> Void) {
            let transition = drag.receive(.cancelled)
            drag.reset()
            switch transition {
            case let transition?: emit(transition, location: nil, channel: nil, onTransition: onTransition)
            case nil: break
            }
        }

        private func emit(_ transition: Drag.Transition, location: CGPoint?, channel: SurfaceInteractionChannel?, onTransition: @MainActor (Drag.Transition) -> Void) {
            let contribution: SurfaceInteraction? =
                switch (transition.phase, transition.sample, location) {
                case (.active, let sample?, let location?): SurfaceInteraction(phase: .dragging, normalizedLocation: location.normalized(in: boundsSize), velocity: sample.velocity)
                default: nil
                }
            let destination = contribution == nil ? nil : channel
            switch activeChannel {
            case let previous? where previous !== destination: previous.update(nil, from: source)
            default: break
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
    var reportsInteraction = true

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed
    @Environment(\.surfaceInteractionChannel) private var inherited
    @State private var tracker = Tracker()

    func body(content: Content) -> some View {
        let channel = reportsInteraction ? inherited : nil
        return content.background {
            channel.map { _ in
                Color.clear.onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size.finiteOrZero
                } action: { size in
                    tracker.boundsSize = size
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }.gesture(
            PointerDragGesture(
                configuration: configuration, coordinateSpace: coordinateSpace, isEnabled: isEnabled && environmentEnabled && !isSuppressed, shouldBegin: shouldBegin,
                receive: { recognizer, converter in
                    tracker.handleRecognizer(recognizer, configuration: configuration, coordinateSpace: coordinateSpace, converter: converter, channel: channel, onTransition: onTransition)
                })
        ).onChange(of: configuration) { tracker.cancel(onTransition: onTransition) }.onDisappear { tracker.cancel(onTransition: onTransition) }
    }
}

private struct PointerDragGesture<Space: CoordinateSpaceProtocol>: NSGestureRecognizerRepresentable {
    @MainActor final class Coordinator: NSObject, NSGestureRecognizerDelegate {
        var parent: PointerDragGesture
        let converter: CoordinateSpaceConverter

        init(parent: PointerDragGesture, converter: CoordinateSpaceConverter) {
            self.parent = parent
            self.converter = converter
        }

        func gestureRecognizerShouldBegin(_ recognizer: NSGestureRecognizer) -> Bool {
            switch (parent.isEnabled, parent.shouldBegin, recognizer as? DragPanRecognizer) {
            case (false, _, _): false
            case (true, nil, _): true
            case (true, let shouldBegin?, let drag?): drag.startEvent.map { event in drag.project(event) { converter.location(in: parent.coordinateSpace) } }.map(shouldBegin) ?? false
            case (true, .some, nil): false
            }
        }

        func gestureRecognizer(_: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith _: NSGestureRecognizer) -> Bool { parent.configuration.allowsSimultaneousRecognition }
    }

    let configuration: Drag.Configuration
    let coordinateSpace: Space
    let isEnabled: Bool
    let shouldBegin: (@MainActor (CGPoint) -> Bool)?
    let receive: @MainActor (DragPanRecognizer, CoordinateSpaceConverter) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(parent: self, converter: converter) }

    func makeNSGestureRecognizer(context: Context) -> DragPanRecognizer {
        let recognizer = DragPanRecognizer(target: nil, action: nil)
        recognizer.allowedTouchTypes = []
        recognizer.delegate = context.coordinator
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: DragPanRecognizer, context: Context) {
        switch context.coordinator.parent.configuration {
        case configuration: break
        default: recognizer.isEnabled = false
        }
        context.coordinator.parent = self
        recognizer.minimumDistance = max(0, configuration.minimumDistance)
        recognizer.button = configuration.button
        recognizer.cancelsOnEscape = configuration.cancelsOnEscape
        recognizer.recognizesSimultaneously = configuration.allowsSimultaneousRecognition
        recognizer.isCancellableByScrollGesture = configuration.isCancellableByScrollGesture
        recognizer.isEnabled = isEnabled
    }

    func handleNSGestureRecognizerAction(_ recognizer: DragPanRecognizer, context: Context) { receive(recognizer, context.converter) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func pointerDrag(
        _ configuration: Drag.Configuration = .init(), coordinateSpace: some CoordinateSpaceProtocol = .local, isEnabled: Bool = true, shouldBegin: (@MainActor (CGPoint) -> Bool)? = nil,
        onTransition: @escaping @MainActor (Drag.Transition) -> Void
    ) -> some View { modifier(PointerDragModifier(configuration: configuration, coordinateSpace: coordinateSpace, isEnabled: isEnabled, shouldBegin: shouldBegin, onTransition: onTransition)) }

    func pointerPress(coordinateSpace: some CoordinateSpaceProtocol, isEnabled: Bool, onTransition: @escaping @MainActor (Drag.Transition) -> Void) -> some View {
        modifier(
            PointerDragModifier(
                configuration: Drag.Configuration(minimumDistance: 0, cancelsOnEscape: false, allowsSimultaneousRecognition: true), coordinateSpace: coordinateSpace, isEnabled: isEnabled,
                shouldBegin: { _ in !NSEvent.modifierFlags.contains(.control) }, onTransition: onTransition, reportsInteraction: false))
    }
}
