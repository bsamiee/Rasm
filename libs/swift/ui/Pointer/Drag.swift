public import AppKit
internal import CoreGraphics
public import Foundation
internal import KeyLayout
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct Drag: Equatable, Sendable {
    // --- [TYPES]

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
            minimumDistance: CGFloat = 2,
            axisLock: AxisLock = .free,
            button: MouseButton = .left,
            isCancellableByScrollGesture: Bool = true,
            cancelsOnEscape: Bool = true,
            allowsSimultaneousRecognition: Bool = false,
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
            CGVector(
                dx: MotionScale.relativeVelocity(gestureVelocity: velocity.dx, from: current.x, to: target.x),
                dy: MotionScale.relativeVelocity(gestureVelocity: velocity.dy, from: current.y, to: target.y),
            )
        }
    }

    public enum Event: Equatable, Sendable {
        case began(location: CGPoint, timestamp: TimeInterval, modifiers: EventModifiers = [])
        case changed(location: CGPoint, timestamp: TimeInterval, velocity: CGVector? = nil, modifiers: EventModifiers = [])
        case ended(location: CGPoint, timestamp: TimeInterval, velocity: CGVector? = nil, modifiers: EventModifiers = [])
        case cancelled
    }

    public struct Transition: Equatable, Sendable {
        public let phase: Phase
        public let sample: Sample?
    }

    // --- [STATE]

    public let configuration: Configuration
    public private(set) var phase: Phase = .idle
    public private(set) var startLocation: CGPoint?
    public private(set) var location: CGPoint?
    public private(set) var lockedAxis: Axis?
    public private(set) var velocity: CGVector = .zero
    public private(set) var modifiers: EventModifiers = []
    private var velocityFilter = PointerVelocityFilter()

    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
    }

    // --- [TRANSITIONS]

    public mutating func receive(_ event: Event) -> Transition? {
        let (transition, next) = evaluating(event)
        self = next
        return transition
    }

    public mutating func reset() {
        self = Self(configuration: configuration)
    }

    public func evaluating(_ event: Event) -> (transition: Transition?, next: Self) {
        switch event {
            case .began(let point, let timestamp, let modifiers):
                begin(at: point, timestamp: timestamp, modifiers: modifiers)
            case .changed(let point, let timestamp, let providedVelocity, let modifiers):
                step(to: point, timestamp: timestamp, providedVelocity: providedVelocity, modifiers: modifiers, isEnd: false)
            case .ended(let point, let timestamp, let providedVelocity, let modifiers):
                step(to: point, timestamp: timestamp, providedVelocity: providedVelocity, modifiers: modifiers, isEnd: true)
            case .cancelled:
                cancel()
        }
    }

    private func begin(at point: CGPoint, timestamp: TimeInterval, modifiers: EventModifiers) -> (Transition?, Self) {
        guard point.isFinite, timestamp.isFinite else { return (nil, self) }
        var next = Self(configuration: configuration)
        next.startLocation = point
        next.location = point
        next.lockedAxis = configuration.axisLock.fixedAxis
        next.modifiers = modifiers
        _ = next.velocityFilter.sample(location: point, timestamp: timestamp)
        guard configuration.minimumDistance <= 0 else {
            next.phase = .pending
            return (Transition(phase: .pending, sample: nil), next)
        }
        next.phase = .active
        let sample = Sample(
            startLocation: point,
            location: point,
            translation: .zero,
            delta: .zero,
            velocity: .zero,
            timestamp: timestamp,
            lockedAxis: next.lockedAxis,
            modifiers: modifiers,
        )
        return (Transition(phase: .active, sample: sample), next)
    }

    private func step(
        to rawPoint: CGPoint,
        timestamp: TimeInterval,
        providedVelocity: CGVector?,
        modifiers: EventModifiers,
        isEnd: Bool,
    ) -> (Transition?, Self) {
        guard let start = startLocation, let previous = location, rawPoint.isFinite, timestamp.isFinite else {
            return (nil, self)
        }
        switch (phase, isEnd) {
            case (.idle, _), (.ended, _), (.cancelled, _):
                return (nil, self)
            case (.pending, true):
                return cancel()
            case (.pending, false):
                var next = self
                next.modifiers = modifiers
                let sampledPoint = next.constrain(rawPoint, from: start, axis: next.lockedAxis)
                guard hypot(rawPoint.x - start.x, rawPoint.y - start.y) >= configuration.minimumDistance else {
                    _ = next.velocityFilter.sample(location: sampledPoint, timestamp: timestamp)
                    return (nil, next)
                }
                let transition = next.advanceSample(
                    to: rawPoint,
                    timestamp: timestamp,
                    providedVelocity: providedVelocity,
                    modifiers: modifiers,
                    nextPhase: .active,
                    start: start,
                    previous: previous,
                )
                return (transition, next)
            case (.active, _):
                var next = self
                let transition = next.advanceSample(
                    to: rawPoint,
                    timestamp: timestamp,
                    providedVelocity: providedVelocity,
                    modifiers: modifiers,
                    nextPhase: isEnd ? .ended : .active,
                    start: start,
                    previous: previous,
                )
                return (transition, next)
        }
    }

    private mutating func advanceSample(
        to rawPoint: CGPoint,
        timestamp: TimeInterval,
        providedVelocity: CGVector?,
        modifiers: EventModifiers,
        nextPhase: Phase,
        start: CGPoint,
        previous: CGPoint,
    ) -> Transition {
        let resolvedAxis = resolveAxis(from: start, to: rawPoint, current: lockedAxis)
        let projected = constrain(rawPoint, from: start, axis: resolvedAxis)
        let resolvedVelocity = resolveVelocity(provided: providedVelocity, location: projected, timestamp: timestamp, axis: resolvedAxis)
        phase = nextPhase
        location = projected
        lockedAxis = resolvedAxis
        velocity = resolvedVelocity
        self.modifiers = modifiers
        let sample = Sample(
            startLocation: start,
            location: projected,
            translation: CGSize(width: projected.x - start.x, height: projected.y - start.y),
            delta: CGSize(width: projected.x - previous.x, height: projected.y - previous.y),
            velocity: resolvedVelocity,
            timestamp: timestamp,
            lockedAxis: resolvedAxis,
            modifiers: modifiers,
        )
        return Transition(phase: nextPhase, sample: sample)
    }

    private func cancel() -> (Transition?, Self) {
        guard phase == .pending || phase == .active else { return (nil, self) }
        var next = self
        next.phase = .cancelled
        next.velocity = .zero
        next.velocityFilter.reset()
        return (Transition(phase: .cancelled, sample: nil), next)
    }

    private func resolveAxis(from start: CGPoint, to point: CGPoint, current: Axis?) -> Axis? {
        if let current { return current }
        switch configuration.axisLock {
            case .free:
                return nil
            case .horizontal:
                return .horizontal
            case .vertical:
                return .vertical
            case .dominant(let threshold):
                let dx = abs(point.x - start.x)
                let dy = abs(point.y - start.y)
                let limit = threshold.isFinite ? max(0, threshold) : 0
                return hypot(dx, dy) >= limit ? (dx >= dy ? .horizontal : .vertical) : nil
        }
    }

    private func constrain(_ point: CGPoint, from start: CGPoint, axis: Axis?) -> CGPoint {
        switch axis {
            case .horizontal: CGPoint(x: point.x, y: start.y)
            case .vertical: CGPoint(x: start.x, y: point.y)
            case nil: point
        }
    }

    private mutating func resolveVelocity(
        provided: CGVector?,
        location: CGPoint,
        timestamp: TimeInterval,
        axis: Axis?,
    ) -> CGVector {
        let filtered = velocityFilter.sample(location: location, timestamp: timestamp)
        let raw: CGVector =
            if let provided, provided.dx.isFinite, provided.dy.isFinite {
                provided
            } else {
                filtered
            }
        return switch axis {
            case .horizontal: CGVector(dx: raw.dx, dy: 0)
            case .vertical: CGVector(dx: 0, dy: raw.dy)
            case nil: raw
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

extension Drag {
    @MainActor
    public final class Session {
        // --- [TYPES]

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

        // --- [STATE]

        public private(set) var drag: Drag
        public private(set) var isActive = false
        public private(set) var startTimestamp: TimeInterval = 0
        public private(set) var mouseNumber: Int64?

        private weak var view: NSView?
        private weak var window: NSWindow?
        private var coordinateMode: CoordinateMode = .screenQuartz
        private var observers: [NotificationCenter.ObservationToken] = []
        private var escapeMonitor: Any?
        private var onTransition: (@MainActor (Drag.Transition, ReleaseReason?) -> Void)?

        public init(configuration: Configuration = .init()) {
            drag = Drag(configuration: configuration)
        }

        isolated deinit {
            teardown()
        }

        // --- [CONTROL]

        @discardableResult
        public func begin(
            with event: NSEvent,
            in view: NSView,
            coordinateMode: CoordinateMode = .screenQuartz,
            onTransition: @escaping @MainActor (Drag.Transition, ReleaseReason?) -> Void,
        ) -> Bool {
            guard let window = event.window, window === (unsafe view.window),
                event.buttonNumber == drag.configuration.button.rawValue,
                let point = point(for: event, in: view, mode: coordinateMode)
            else { return false }

            if isActive { cancel(reason: .cancelled) }

            self.view = view
            self.window = window
            self.coordinateMode = coordinateMode
            self.onTransition = onTransition
            startTimestamp = event.timestamp
            mouseNumber = event.cgEvent?.getIntegerValueField(.mouseEventNumber)
            isActive = true

            installObservers(for: window)
            if drag.configuration.cancelsOnEscape {
                installEscapeMonitor(for: window)
            }

            if let transition = drag.receive(.began(location: point, timestamp: event.timestamp, modifiers: EventModifiers(appKitFlags: event.modifierFlags))) {
                onTransition(transition, nil)
            }
            return true
        }

        @discardableResult
        public func update(with event: NSEvent) -> Bool {
            guard isActive, let view, let window, event.window === window,
                event.timestamp >= startTimestamp,
                let point = point(for: event, in: view, mode: coordinateMode)
            else { return false }

            let transition = drag.receive(.changed(location: point, timestamp: event.timestamp, modifiers: EventModifiers(appKitFlags: event.modifierFlags)))
            if let transition { onTransition?(transition, nil) }
            return transition != nil
        }

        @discardableResult
        public func end(with event: NSEvent) -> Bool {
            guard isActive, let view, let window, event.window === window,
                event.buttonNumber == drag.configuration.button.rawValue,
                event.timestamp >= startTimestamp,
                let point = point(for: event, in: view, mode: coordinateMode)
            else { return false }

            if let expected = mouseNumber, let actual = event.cgEvent?.getIntegerValueField(.mouseEventNumber), expected != actual {
                return false
            }

            let callback = onTransition
            let transition = drag.receive(.ended(location: point, timestamp: event.timestamp, modifiers: EventModifiers(appKitFlags: event.modifierFlags)))
            teardown()
            if let transition {
                let reason: ReleaseReason = transition.phase == .ended ? .ended : .cancelled
                callback?(transition, reason)
            }
            return true
        }

        public func cancel(reason: ReleaseReason = .cancelled) {
            guard isActive else { return }
            let callback = onTransition
            let transition = drag.receive(.cancelled)
            teardown()
            if let transition { callback?(transition, reason) }
        }

        // --- [LIFECYCLE]

        private func teardown() {
            isActive = false
            mouseNumber = nil
            view = nil
            window = nil
            onTransition = nil
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
            observers.removeAll()
            drag.reset()
        }

        private func installObservers(for window: NSWindow) {
            let center = NotificationCenter.default
            let workspace = NSWorkspace.shared.notificationCenter
            let app = NSApplication.shared
            let onInvalidate: @MainActor () -> Void = { [weak self] in
                self?.cancel(reason: .windowInvalidated)
            }
            let occlusionToken = center.addObserver(of: window, for: .didChangeOcclusionState) { [weak self, weak window] _ in
                if window?.isVisible != true || window?.isOnActiveSpace != true {
                    self?.cancel(reason: .windowInvalidated)
                }
            }
            let resignActiveToken = center.addObserver(of: app, for: .willResignActive) { [weak self, weak window] _ in
                let isNonactivating = window?.styleMask.contains(.nonactivatingPanel) == true
                if !isNonactivating || window?.hidesOnDeactivate == true {
                    self?.cancel(reason: .applicationResigned)
                }
            }
            let spaceToken = workspace.addObserver(of: NSWorkspace.shared, for: .activeSpaceDidChange) { _ in
                await onInvalidate()
            }
            observers = [
                center.addObserver(of: window, for: .willClose) { _ in onInvalidate() },
                center.addObserver(of: window, for: .didResignKey) { _ in onInvalidate() },
                center.addObserver(of: window, for: .willMiniaturize) { _ in onInvalidate() },
                center.addObserver(of: window, for: .willEnterFullScreen) { _ in onInvalidate() },
                center.addObserver(of: window, for: .willStartLiveResize) { _ in onInvalidate() },
                center.addObserver(of: window, for: .willBeginSheet) { _ in onInvalidate() },
                center.addObserver(of: app, for: .didChangeScreenParameters) { _ in onInvalidate() },
                occlusionToken,
                resignActiveToken,
                spaceToken,
            ]
        }

        private func installEscapeMonitor(for window: NSWindow) {
            let escapeCode = UInt16(Key.Special.escape.codes.key)
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
                guard let self, isActive, let window,
                    event.window === window || !window.canBecomeKey,
                    event.timestamp >= startTimestamp, event.keyCode == escapeCode
                else { return event }
                cancel(reason: .escapeKey)
                return nil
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
    }
}

@MainActor
private final class DragPanRecognizer: NSPanGestureRecognizer {
    // --- [STATE]

    var minimumDistance: CGFloat = 2
    private var startWindowLocation: CGPoint?

    // --- [LIFECYCLE]

    override func reset() {
        super.reset()
        startWindowLocation = nil
    }

    // --- [EVENTS]

    override func mouseDown(with event: NSEvent) {
        beginTrackingIfMatching(event, button: .left)
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        beginTrackingIfMatching(event, button: .right)
        super.rightMouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if let button = MouseButton(rawValue: event.buttonNumber) {
            beginTrackingIfMatching(event, button: button)
        }
        super.otherMouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        advanceTrackingIfThresholdMet(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        super.rightMouseDragged(with: event)
        advanceTrackingIfThresholdMet(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        super.otherMouseDragged(with: event)
        advanceTrackingIfThresholdMet(event)
    }

    override func mouseCancelled(with event: NSEvent) {
        super.mouseCancelled(with: event)
        if state == .began || state == .changed { state = .cancelled }
    }

    private func beginTrackingIfMatching(_ event: NSEvent, button: MouseButton) {
        guard (buttonMask & button.mask) != 0, state == .possible else { return }
        startWindowLocation = event.locationInWindow
        if minimumDistance <= 0 { state = .began }
    }

    private func advanceTrackingIfThresholdMet(_ event: NSEvent) {
        guard state == .possible, let start = startWindowLocation else { return }
        let current = event.locationInWindow
        if hypot(current.x - start.x, current.y - start.y) >= minimumDistance {
            state = .began
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func pointerDrag(
        _ configuration: Drag.Configuration = .init(),
        coordinateSpace: some CoordinateSpaceProtocol = .local,
        isEnabled: Bool = true,
        shouldBegin: (@MainActor (CGPoint) -> Bool)? = nil,
        onTransition: @escaping @MainActor (Drag.Transition) -> Void,
    ) -> some View {
        modifier(
            PointerDragModifier(
                configuration: configuration,
                coordinateSpace: coordinateSpace,
                isEnabled: isEnabled,
                shouldBegin: shouldBegin,
                onTransition: onTransition,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct PointerDragModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    @MainActor
    private final class Tracker {
        var drag: Drag
        var boundsSize: CGSize = .zero
        private weak var activeChannel: SurfaceInteractionChannel?

        init(configuration: Drag.Configuration) {
            drag = Drag(configuration: configuration)
        }

        func handleRecognizer(
            _ state: NSGestureRecognizer.State,
            coordinateSpace: Space,
            converter: NSGestureRecognizerRepresentableCoordinateSpaceConverter,
            modifiers: NSEvent.ModifierFlags,
            channel: SurfaceInteractionChannel?,
            onTransition: @MainActor (Drag.Transition) -> Void,
        ) {
            let location = converter.location(in: coordinateSpace)
            let velocity = converter.velocity(in: coordinateSpace).map { point in CGVector(dx: point.x, dy: point.y) }
            let timestamp = ProcessInfo.processInfo.systemUptime
            let eventModifiers = EventModifiers(appKitFlags: modifiers)

            switch state {
                case .began:
                    if drag.phase != .idle { drag.reset() }
                    let translation = converter.translation(in: coordinateSpace)
                    let startPoint =
                        if let translation, translation.x.isFinite, translation.y.isFinite {
                            CGPoint(x: location.x - translation.x, y: location.y - translation.y)
                        } else {
                            location
                        }
                    if let began = drag.receive(.began(location: startPoint, timestamp: timestamp, modifiers: eventModifiers)) {
                        emit(began, channel: channel, onTransition: onTransition)
                    }
                    if drag.phase == .pending,
                        let firstChange = drag.receive(.changed(location: location, timestamp: timestamp, velocity: velocity, modifiers: eventModifiers))
                    {
                        emit(firstChange, channel: channel, onTransition: onTransition)
                    }
                case .changed:
                    if let changed = drag.receive(.changed(location: location, timestamp: timestamp, velocity: velocity, modifiers: eventModifiers)) {
                        emit(changed, channel: channel, onTransition: onTransition)
                    }
                case .ended:
                    if let ended = drag.receive(.ended(location: location, timestamp: timestamp, velocity: velocity, modifiers: eventModifiers)) {
                        emit(ended, channel: channel, onTransition: onTransition)
                    }
                    drag.reset()
                case .cancelled, .failed:
                    cancel(channel: channel, onTransition: onTransition)
                default:
                    break
            }
        }

        func cancel(channel: SurfaceInteractionChannel?, onTransition: @MainActor (Drag.Transition) -> Void) {
            guard let transition = drag.receive(.cancelled) else { return }
            emit(transition, channel: channel, onTransition: onTransition)
            drag.reset()
        }

        func updateConfiguration(_ configuration: Drag.Configuration, channel: SurfaceInteractionChannel?, onTransition: @MainActor (Drag.Transition) -> Void) {
            if drag.phase == .pending || drag.phase == .active { cancel(channel: channel, onTransition: onTransition) }
            drag = Drag(configuration: configuration)
        }

        private func emit(
            _ transition: Drag.Transition,
            channel: SurfaceInteractionChannel?,
            onTransition: @MainActor (Drag.Transition) -> Void,
        ) {
            if let activeChannel, activeChannel !== channel {
                activeChannel.reset()
            }
            if let channel {
                switch (transition.phase, transition.sample) {
                    case (.active, let sample?):
                        activeChannel = channel
                        channel.update(SurfaceInteraction(phase: .dragging, normalizedLocation: sample.location.normalized(in: boundsSize), velocity: sample.velocity))
                    case (.ended, _), (.cancelled, _), (.idle, _):
                        activeChannel = nil
                        channel.reset()
                    case (.pending, _), (.active, nil):
                        break
                }
            } else {
                activeChannel = nil
            }
            onTransition(transition)
        }
    }

    let configuration: Drag.Configuration
    let coordinateSpace: Space
    let isEnabled: Bool
    let shouldBegin: (@MainActor (CGPoint) -> Bool)?
    let onTransition: @MainActor (Drag.Transition) -> Void

    @Environment(\.isEnabled) private var environmentEnabled
    @Environment(\.surfaceInteractionChannel) private var channel
    @State private var tracker: Tracker
    @State private var cancellationToken: UInt64 = 0

    init(
        configuration: Drag.Configuration,
        coordinateSpace: Space,
        isEnabled: Bool,
        shouldBegin: (@MainActor (CGPoint) -> Bool)?,
        onTransition: @escaping @MainActor (Drag.Transition) -> Void,
    ) {
        self.configuration = configuration
        self.coordinateSpace = coordinateSpace
        self.isEnabled = isEnabled
        self.shouldBegin = shouldBegin
        self.onTransition = onTransition
        _tracker = State(initialValue: Tracker(configuration: configuration))
    }

    private var activeEnabled: Bool {
        isEnabled && environmentEnabled
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size.finiteOrZero
            } action: { size in
                tracker.boundsSize = size
            }
            .gesture(
                PointerDragGesture(
                    configuration: configuration,
                    coordinateSpace: coordinateSpace,
                    isEnabled: activeEnabled,
                    cancellationToken: cancellationToken,
                    shouldBegin: shouldBegin,
                    receive: { state, converter, modifiers in
                        tracker.handleRecognizer(
                            state,
                            coordinateSpace: coordinateSpace,
                            converter: converter,
                            modifiers: modifiers,
                            channel: channel,
                            onTransition: onTransition,
                        )
                    },
                )
            )
            .onKeyPress(.escape) {
                guard configuration.cancelsOnEscape, tracker.drag.phase == .pending || tracker.drag.phase == .active else { return .ignored }
                cancellationToken &+= 1
                tracker.cancel(channel: channel, onTransition: onTransition)
                return .handled
            }
            .onChange(of: activeEnabled) { _, enabled in
                if !enabled { tracker.cancel(channel: channel, onTransition: onTransition) }
            }
            .onChange(of: configuration) { _, updated in
                tracker.updateConfiguration(updated, channel: channel, onTransition: onTransition)
            }
            .onDisappear {
                tracker.cancel(channel: channel, onTransition: onTransition)
            }
    }
}

private struct PointerDragGesture<Space: CoordinateSpaceProtocol>: NSGestureRecognizerRepresentable {
    @MainActor
    final class Coordinator: NSObject, NSGestureRecognizerDelegate {
        var parent: PointerDragGesture
        let converter: CoordinateSpaceConverter
        var lastCancellationToken: UInt64 = 0

        init(parent: PointerDragGesture, converter: CoordinateSpaceConverter) {
            self.parent = parent
            self.converter = converter
        }

        func gestureRecognizerShouldBegin(_: NSGestureRecognizer) -> Bool {
            guard parent.isEnabled else { return false }
            guard let shouldBegin = parent.shouldBegin else { return true }
            return shouldBegin(converter.location(in: parent.coordinateSpace))
        }

        func gestureRecognizer(
            _: NSGestureRecognizer,
            shouldRecognizeSimultaneouslyWith _: NSGestureRecognizer,
        ) -> Bool {
            parent.configuration.allowsSimultaneousRecognition
        }
    }

    let configuration: Drag.Configuration
    let coordinateSpace: Space
    let isEnabled: Bool
    let cancellationToken: UInt64
    let shouldBegin: (@MainActor (CGPoint) -> Bool)?
    let receive: @MainActor (NSGestureRecognizer.State, CoordinateSpaceConverter, NSEvent.ModifierFlags) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(parent: self, converter: converter)
    }

    func makeNSGestureRecognizer(context: Context) -> DragPanRecognizer {
        let recognizer = DragPanRecognizer(target: nil, action: nil)
        recognizer.allowedTouchTypes = []
        recognizer.delegate = context.coordinator
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: DragPanRecognizer, context: Context) {
        context.coordinator.parent = self
        recognizer.minimumDistance = configuration.minimumDistance
        recognizer.buttonMask = configuration.button.mask
        recognizer.isCancellableByScrollGesture = configuration.isCancellableByScrollGesture
        if context.coordinator.lastCancellationToken != cancellationToken {
            context.coordinator.lastCancellationToken = cancellationToken
            recognizer.isEnabled = false
        }
        recognizer.isEnabled = isEnabled
    }

    func handleNSGestureRecognizerAction(_ recognizer: DragPanRecognizer, context: Context) {
        receive(recognizer.state, context.converter, recognizer.modifierFlags)
    }
}
