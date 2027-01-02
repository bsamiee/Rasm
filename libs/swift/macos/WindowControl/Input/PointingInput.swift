internal import AppKit
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
public import Desktop
internal import Dispatch
internal import Encoding
public import Foundation
public import InputMapping
internal import Interface
internal import Keyboard
internal import MemberwiseInit
public import Pointer
internal import Synchronization
public import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public final class PointingInput<Action: Codable & Hashable & Sendable>: Sendable {
    public final class Routes: Sendable {
        let devices: Set<ObjectIdentifier>
        let senders: [UInt64: PointingDevice]
        let pads: [MultitouchDevice.ID: PointingDevice]
        let router: InputRouter<Action>
        let menu: @Sendable (PhysicalEvent) -> Bool
        let media: @Sendable (CGEvent) -> Bool
        let isVirtual: @Sendable (UInt64) -> Bool
        let screens: [Display]
        let usesKeys: Bool
        let excludedKeyboards: Set<UInt64>

        public init(
            _ devices: some Collection<PointingDevice>, screens: [Display], router: InputRouter<Action>, usesKeys: Bool = false, excludedKeyboards: Set<UInt64> = [],
            menu: @escaping @Sendable (PhysicalEvent) -> Bool = { _ in false }, media: @escaping @Sendable (CGEvent) -> Bool = { _ in false },
            isVirtual: @escaping @Sendable (UInt64) -> Bool = { _ in false }
        ) {
            (self.screens, self.router, self.usesKeys, self.excludedKeyboards) = (screens, router, usesKeys, excludedKeyboards)
            (self.menu, self.media, self.isVirtual) = (menu, media, isVirtual)
            func unique<Key: Hashable>(_ pairs: [(Key, PointingDevice)]) -> [Key: PointingDevice] {
                Dictionary(grouping: pairs, by: \.0).compactMapValues { owners in owners.count == 1 ? owners.first?.1 : nil }
            }
            self.devices = Set(devices.map(ObjectIdentifier.init))
            senders = unique(devices.flatMap { device in device.senders.map { ($0, device) } })
            pads = unique(devices.compactMap { device in device.pad.map { ($0.id, device) } })
        }

        func accepts(_ input: PhysicalEvent) -> PhysicalEvent.Route { router.route(input, intercept: menu) }

        func receive(_ observation: WindowController.ContactObservation) {
            let sender = observation.isSenderCurrent ? observation.senderID.flatMap { sender in senders[sender] } : nil
            (sender ?? pads[observation.device.id])?.receive(observation, through: router)
        }
    }

    private struct Issue: Sendable {
        let generation: UInt64
        let device: PointingDevice
        let notice: PointingDevice.Notice
    }

    private enum Sample {
        case key(UInt16, PhysicalEvent.Edge)
        case media
        case scroll(WheelEvent.Quartz, WheelEvent.Timing)
        case pressure(Int)
        case moved
        case button(MouseButton, MouseButton.Phase)
        case gesture(DockSwipe?)
        case cancelled

        init?(_ type: CGEventType, _ event: CGEvent, dock: DockSwipe?) {
            switch (type, MouseButton.Change(event)) {
            case (.keyDown, _), (.keyUp, _):
                switch UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode)) {
                case let code?: self = .key(code, type == .keyDown ? .down : .up)
                case nil: return nil
                }
            case (.flagsChanged, _), (MediaKey.eventType, _): self = .media
            case (.scrollWheel, _):
                switch WheelEvent.Quartz(event).flatMap({ wheel in wheel.timing(readAt: event.uptime()).map { timing in (wheel, timing) } }) {
                case (let wheel, let timing)?: self = .scroll(wheel, timing)
                case nil: return nil
                }
            case (.mouseMoved, _), (_, .button(_, .dragged)?): self = .moved
            case (_, .button(let button, let phase)?): self = .button(button, phase)
            case (_, .cancelled?): self = .cancelled
            case _ where type.rawValue == NSEvent.EventType.pressure.rawValue:
                switch NSEvent(cgEvent: event) {
                case let pressure? where pressure.type == .pressure: self = .pressure(pressure.stage)
                default: return nil
                }
            default: self = .gesture(dock)
            }
        }
    }

    private struct Presses: Sendable {
        var clicks: [PhysicalEvent.Source: Trigger] = [:]
        var keys: Set<PhysicalEvent.Source> = []
        var deferred: [PhysicalEvent.Source: (timestamp: Duration, count: Int64?)] = [:]

        init(capacity: Int) {
            clicks.reserveCapacity(capacity)
            keys.reserveCapacity(capacity)
            deferred.reserveCapacity(capacity)
        }

        mutating func clear() {
            clicks.removeAll(keepingCapacity: true)
            keys.removeAll(keepingCapacity: true)
            deferred.removeAll(keepingCapacity: true)
        }

        mutating func remove(_ device: UUID) {
            clicks = clicks.filter { source, _ in source.device != device }
            keys = keys.filter { source in source.device != device }
            deferred = deferred.filter { source, _ in source.device != device }
        }
    }

    private struct Pointing: Sendable {
        var track = PointerTrack()
        var bounds = CGRect.null
        var scrolls: [UInt64?: ScrollGesture] = [:]

        init(capacity: Int) { scrolls.reserveCapacity(capacity) }

        mutating func clear() {
            (track, bounds) = (PointerTrack(), .null)
            scrolls.removeAll(keepingCapacity: true)
        }
    }

    private let notices: InputBuffer<Issue>
    private let current = Mutex<Routes?>(nil)
    private let generation = Atomic<UInt64>(0)
    private let presses: Mutex<Presses>
    private let pointing: Mutex<Pointing>
    private let tag: Int64
    private let pointsPerLine: Double
    private var routes: Routes? { current.withLock { $0 } }

    public init(capacity: Int, taggedWith tag: Int64, pointsPerLine: Double = CGEventSource.pointsPerLine()) {
        (notices, self.tag, self.pointsPerLine) = (InputBuffer(capacity: capacity), tag, pointsPerLine)
        presses = Mutex(Presses(capacity: capacity))
        pointing = Mutex(Pointing(capacity: capacity))
        notices.start { [weak self] issue in self?.deliver(issue) }
    }

    public var filter: WindowController.InputFilter {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .keyDown, .keyUp, .flagsChanged, .systemDefined, .pressure]
        return .init(mask: MouseButton.eventMask | WindowController.InputFilter.gestureMask | CGEventMask(events.rawValue), excludingSourceUserData: [tag], cancel: cancel, filter: receive)
    }

    // --- [LIFETIME]

    public func store(_ next: Routes?) {
        let prior = current.withLock { exchange(&$0, with: next) }
        switch next {
        case nil: interrupt(prior)
        case .some: pointing.withLock { state in state.bounds = .null }
        }
    }

    public func remove(_ device: PointingDevice) {
        presses.withLock { presses in presses.remove(device.id) }
        pointing.withLock { pointing in device.senders.forEach { sender in pointing.scrolls[sender] = nil } }
        routes?.router.cancel(device: device.id)
    }

    public func cancel() { interrupt(routes) }

    private func interrupt(_ current: Routes?) {
        generation.wrappingAdd(1, ordering: .acquiringAndReleasing)
        presses.withLock { presses in presses.clear() }
        pointing.withLock { pointing in pointing.clear() }
        current?.router.cancel()
    }

    private func deliver(_ issue: Issue?) {
        switch (issue, routes) {
        case (nil, let routes): interrupt(routes)
        case (let issue?, let routes?) where issue.generation == generation.load(ordering: .acquiring) && routes.devices.contains(ObjectIdentifier(issue.device)):
            issue.device.receive(issue.notice, route: routes.accepts)
        case (.some, _): return
        }
    }

    public func observe(_ observation: WindowController.ContactObservation) { routes?.receive(observation) }

    public func accepts(_ event: PhysicalEvent) -> PhysicalEvent.Route { routes?.accepts(event) ?? .consume }

    // --- [REPLAY]

    public func replay(_ event: PhysicalEvent, opening down: PhysicalEvent) throws(PointerError) {
        let key = PhysicalEvent.Source(down)
        let pending = presses.withLock { presses in presses.deferred[key]?.timestamp == down.timestamp ? presses.deferred.removeValue(forKey: key) : nil }
        let edges = event.edge == .up ? [down, event] : [down]
        let source = try CGEventSource.synthetic(taggedWith: tag)
        let events = try pending.map { press throws(PointerError) in try edges.map { edge throws(PointerError) in try Self.event(edge, opening: down, clickCount: press.count, from: source) } }
        events?.forEach { event in event.post(tap: .cgSessionEventTap) }
    }

    private static func event(_ edge: PhysicalEvent, opening down: PhysicalEvent, clickCount: Int64?, from source: CGEventSource) throws(PointerError) -> CGEvent {
        switch down.trigger {
        case .keyCode(let code):
            let event = try PointerError.require(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: edge.edge != .up), or: .eventCreation)
            event.flags = edge.modifiers
            return event
        default:
            let location = try PointerError.require(edge.location ?? down.location, or: .eventCreation)
            return try source.mouseEvent(down.trigger[case: \.button] ?? .left, edge.edge == .up ? .up : .down, at: location, clickCount: clickCount, flags: edge.modifiers)
        }
    }

    private func decide(_ route: PhysicalEvent.Route, for press: PhysicalEvent, on event: CGEvent) -> CGEvent? {
        let key = PhysicalEvent.Source(press)
        let isKey = event.type == .keyDown
        let isRepeated = isKey && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let recorded: Void? = presses.withLockIfAvailable { presses in
            presses.deferred[key] =
                switch (route, press.edge) {
                case (.deferInput, .down) where !isRepeated: (press.timestamp, isKey ? nil : event.getIntegerValueField(.mouseEventClickState))
                case (.consume, .up), (.pass, .up), (_, .cancel): nil
                case (_, .down), (_, .up), (_, .change), (_, .pulse): presses.deferred[key]
                }
        }
        switch recorded {
        case .some: return route == .pass ? event : nil
        case nil:
            notices.interrupt()
            return event
        }
    }

    // --- [ROUTING]

    private func receive(_ type: CGEventType, _ event: CGEvent) -> CGEvent? {
        let dock = type == DockSwipe.eventType ? DockSwipe(event) : nil
        let sender = dock?.senderID ?? event.senderID
        let available = self.current.withLockIfAvailable { $0 } ?? nil
        let current = available.flatMap { routes in sender.map(routes.isVirtual) == true ? nil : routes }
        switch (current, Sample(type, event, dock: dock)) {
        case (nil, _), (_, nil): return event
        case (let routes?, let sample?):
            let device = sender.flatMap { sender in routes.senders[sender] }
            let issued = generation.load(ordering: .acquiring)
            let (output, notice) = route(sample, event, from: sender, on: device, through: routes)
            notices.submit(device.flatMap { device in notice.map { notice in Issue(generation: issued, device: device, notice: notice) } })
            return output
        }
    }

    private func route(_ sample: Sample, _ event: CGEvent, from sender: UInt64?, on device: PointingDevice?, through routes: Routes) -> (output: CGEvent?, notice: PointingDevice.Notice?) {
        func input(_ trigger: Trigger, _ edge: PhysicalEvent.Edge, delta: SIMD2<Double> = .zero) -> PhysicalEvent {
            PhysicalEvent(trigger: trigger, edge: edge, timestamp: event.uptime(), device: device?.id, modifiers: event.flags, delta: delta, location: event.location, instance: sender)
        }
        switch sample {
        case .key(let code, let edge): return (key(input(.keyCode(code), edge), code: code, event, from: sender, through: routes), nil)
        case .media: return (routes.media(event) ? nil : event, nil)
        case .scroll(let wheel, let timing): return scroll(wheel, at: timing, event, on: device, through: routes)
        case .pressure(let stage):
            let result = device?.press(stage, from: sender, at: event.uptime()) { trigger, edge in routes.router.route(input(trigger, edge)) }
            return (result?.isConsumed == true ? nil : event, result?.notice)
        case .moved: return move(event, as: input(.movement, .change, delta: event.pointerDelta), from: sender, on: device, through: routes)
        case .button(let button, let phase): return press(input(.button(button), phase == .up ? .up : .down), event, from: sender, on: device, through: routes)
        case .gesture(let dock):
            let isSuppressed = device?.suppresses(sender) { gesture in dock.map { dock in dock.motion.matches(gesture) } ?? true }
            return (isSuppressed == true ? nil : event, nil)
        case .cancelled:
            notices.interrupt()
            return (event, nil)
        }
    }

    // --- [KEYS]

    private func key(_ key: PhysicalEvent, code: UInt16, _ event: CGEvent, from sender: UInt64?, through routes: Routes) -> CGEvent? {
        let source = PhysicalEvent.Source(key)
        let isRecording = routes.router.isRecording(key)
        let isHeld = presses.withLockIfAvailable { presses in key.edge == .up ? presses.keys.remove(source) != nil : presses.keys.contains(source) } ?? false
        let isAccepted = isRecording || isHeld || key.edge == .down && routes.usesKeys && sender.map(routes.excludedKeyboards.contains) != true
        switch code {
        case Key.Special.escape.codes.key where !isRecording && !isHeld && routes.menu(key): return nil
        case _ where isAccepted && key.edge == .down:
            let down = presses.withLockIfAvailable { $0.keys.insert(source).inserted }
            return down == nil ? event : decide(routes.router.route(key), for: key, on: event)
        case _ where isAccepted: return decide(routes.router.route(key), for: key, on: event)
        default: return event
        }
    }

    // --- [BUTTONS]

    private func press(_ press: PhysicalEvent, _ event: CGEvent, from sender: UInt64?, on device: PointingDevice?, through routes: Routes) -> (output: CGEvent?, notice: PointingDevice.Notice?) {
        let key = PhysicalEvent.Source(press)
        let click = press.edge == .down && press.trigger == .button(.left) ? device?.click(from: sender, at: press.timestamp) : nil
        let trigger =
            presses.withLockIfAvailable { presses -> Trigger? in
                let held = presses.clicks.removeValue(forKey: key)
                presses.clicks[key] = click.map { click in .gesture(.click, fingers: click.fingers) }
                return press.edge == .down ? presses.clicks[key] : held
            } ?? nil
        let notice: PointingDevice.Notice = click.map { click in .click(force: click.force) } ?? .activity(event.location)
        let gesture = trigger.map { trigger in
            var gesture = press
            gesture.trigger = trigger
            return (input: gesture, route: routes.menu(gesture) || routes.menu(press) ? PhysicalEvent.Route.consume : routes.router.route(gesture))
        }
        switch gesture {
        case (let input, let route)? where route != .pass: return (decide(route, for: input, on: event), notice)
        case .some: return (decide(routes.router.route(press), for: press, on: event), notice)
        case nil: return (decide(routes.accepts(press), for: press, on: event), notice)
        }
    }

    // --- [POINTING]

    private func move(_ event: CGEvent, as sample: PhysicalEvent, from sender: UInt64?, on device: PointingDevice?, through routes: Routes) -> (output: CGEvent?, notice: PointingDevice.Notice?) {
        let delivery = device?.delivery.withLockIfAvailable { $0 }
        let axes = delivery?.axes
        let accepted = routes.accepts(sample) == .pass
        let drag = delivery?.conversion.flatMap { conversion in
            conversion.displacement(axes?(sample.delta) ?? sample.delta, flags: event.flags).map { distance in
                PointingDevice.Notice.motion(distance, conversion, sample.timestamp, .init(location: event.location, flags: event.flags.subtracting(CGEventFlags(rawValue: conversion.modifiers))))
            }
        }
        let isDelivered = accepted && drag == nil
        let isElsewhere =
            pointing.withLockIfAvailable { pointing in
                let changes = pointing.track.move(event, from: sender, by: axes, isDelivered: isDelivered)
                let leaves = changes || !pointing.bounds.contains(event.location)
                pointing.bounds = leaves ? routes.screens.display(at: event.location)?.bounds ?? .infinite : pointing.bounds
                return leaves
            } ?? false
        let notice: PointingDevice.Notice? = isElsewhere ? .activity(event.location) : nil
        return (isDelivered ? event : nil, accepted ? drag ?? notice : notice)
    }

    // --- [WHEELS]

    private func scroll(
        _ raw: WheelEvent.Quartz, at timing: WheelEvent.Timing, _ event: CGEvent, on device: PointingDevice?, through routes: Routes
    ) -> (output: CGEvent?, notice: PointingDevice.Notice?) {
        let delivery = device?.delivery.withLockIfAvailable { $0 } ?? PointingDevice.Delivery()
        let suppressed = timing.stage == .impulse ? delivery.transform.output(for: delivery.diverted.union(delivery.posted)) : []
        event.rewriteScroll(horizontal: delivery.horizontal, vertical: delivery.vertical, depth: delivery.depth, transform: delivery.transform, suppressing: suppressed)
        let wheel = WheelEvent.Quartz(event) ?? raw
        let delta = wheel.displacement(pointsPerLine: pointsPerLine)
        switch timing.stage {
        case .ignored, .preview: return (event, nil)
        case .impulse:
            let steps = raw.steps
            var posted = SIMD3<Int64>.zero
            let candidates = WheelEvent.Axes(WheelEvent.Axis.allCases).subtracting(suppressed)
            let consumed = wheel.consumeImpulses(pointsPerLine: pointsPerLine) { axis, amount in
                let input = PhysicalEvent(
                    trigger: .wheel(axis.trigger), edge: .pulse, timestamp: timing.timestamp, device: device?.id, modifiers: wheel.flags, delta: axis.delta(amount), location: wheel.location,
                    instance: wheel.senderID)
                return routes.accepts(input) != .pass
            }
            WheelEvent.Axis.allCases.forEach { axis in posted[axis.index] = delivery.posted.contains(axis) ? Int64(exactly: steps[axis.index].rounded()) ?? 0 : 0 }
            event.rewriteScroll(suppressing: consumed)
            let remaining = WheelEvent.Axis.allCases.contains { axis in !consumed.contains(axis) && delta[axis.index] != 0 }
            return (remaining || suppressed.isEmpty && consumed.isEmpty ? event : nil, .impulse(wheel, timing, posted, candidates))
        case _ where device?.suppresses(wheel.senderID, { gesture in gesture.gesture == .swipe }) == true:
            _ = pointing.withLockIfAvailable { pointing in pointing.scrolls[wheel.senderID] = nil }
            return (nil, .interrupted)
        case .gesture, .momentum: return follow(wheel, by: delta, at: timing, event, on: device, replacingMomentum: delivery.momentum != nil, through: routes)
        }
    }

    private func follow(
        _ wheel: WheelEvent.Quartz, by delta: SIMD3<Double>, at timing: WheelEvent.Timing, _ event: CGEvent, on device: PointingDevice?, replacingMomentum: Bool, through routes: Routes
    ) -> (output: CGEvent?, notice: PointingDevice.Notice?) {
        let sample = pointing.withLockIfAvailable { pointing in pointing.scrolls[wheel.senderID, default: ScrollGesture()].receive(delta, at: timing, replacingMomentum: replacingMomentum) } ?? nil
        switch sample {
        case nil: return (event, .scroll(wheel, timing, nil))
        case let replaced? where replaced.isReplacedMomentum: return (nil, nil)
        case let sample?:
            let input = PhysicalEvent(
                trigger: .wheel(sample.axis.trigger), edge: PhysicalEvent.Edge(sample.phase), timestamp: timing.timestamp, device: device?.id, modifiers: wheel.flags,
                delta: sample.axis == .depth ? sample.axis.delta(delta.z) : SIMD2(delta.x, delta.y), location: wheel.location, instance: wheel.senderID)
            switch routes.accepts(input) {
            case .pass: return (event, .scroll(wheel, timing, sample))
            case .consume, .replay, .deferInput:
                _ = pointing.withLockIfAvailable { pointing in pointing.scrolls[wheel.senderID]?.keepMomentum() }
                return (nil, .interrupted)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WheelEvent.Quartz { fileprivate var origin: ScrollSession.Origin { ScrollSession.Origin(location: location, flags: flags) } }

extension PhysicalEvent.Edge {
    fileprivate init(_ phase: GesturePhase?) {
        switch phase {
        case .began: self = .down
        case .changed: self = .change
        case .ended: self = .up
        case .cancelled: self = .cancel
        case nil: self = .pulse
        }
    }
}

public final class PointingDevice: Sendable {
    fileprivate enum Notice: Sendable {
        case activity(CGPoint)
        case motion(SIMD3<Double>, ScrollSession.Conversion, Duration, ScrollSession.Origin)
        case click(force: Double?)
        case press(stage: Int, force: Double?)
        case impulse(WheelEvent.Quartz, WheelEvent.Timing, SIMD3<Int64>, WheelEvent.Axes)
        case scroll(WheelEvent.Quartz, WheelEvent.Timing, ScrollGesture.Sample?)
        case interrupted
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Delivery: Equatable, Sendable {
        public var axes: PointerAxes?
        public var conversion: ScrollSession.Conversion?
        public var horizontal: WheelEvent.Direction?
        public var vertical: WheelEvent.Direction?
        public var depth: WheelEvent.Direction?
        public var transform: WheelEvent.Transform = .init()
        public var posted: WheelEvent.Axes = []
        public var diverted: WheelEvent.Axes = []
        public var momentum: Duration?
        public var sensor: PointerCalibration?
    }

    public struct Measured: Sendable {
        public let pointer: PointerMeasurement.Reading
        public let presses: PressMeasurement.Reading
    }

    @MemberwiseInit(.public) public struct Diversion: Equatable, Sendable {
        public let axes: WheelEvent.Axes
        public let usesFineSteps: Bool
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Configuration: Equatable, Sendable {
        public var delivery: Delivery = .init()
        public var channels: [WheelEvent.Axis: ScrollSession.Channel] = [:]
        public var diversion: Diversion?
        public var tapDuration: Duration = .zero
        public var failure: PointerError?
    }

    private final class Pressure: Sendable { let consumed = Atomic(false) }

    private struct Contacts: Sendable {
        var recognizer: ContactRecognizer
        var latest: WindowController.ContactObservation?
        var claim: (gesture: TouchRecognizer.Event, observation: WindowController.ContactObservation)?
        let pressure = Pressure()

        func isFollowed(by sender: UInt64?) -> Bool { latest?.matches(sender) == true }

        mutating func receive<Action>(_ observation: WindowController.ContactObservation, through router: InputRouter<Action>) -> (retiring: InputRouter<Action>?, events: [ContactRecognizer.Event]) {
            let isReplaced = latest.map { latest in latest.registrationID != observation.registrationID || latest.senderID != observation.senderID } == true
            let interval = recognizer.tapDuration
            switch observation.update {
            case .cancelled where isReplaced: return (nil, [])
            case .cancelled:
                self = Self(recognizer: ContactRecognizer(tapDuration: interval))
                return (router, [])
            case .frame(let frame, let isResting):
                self = isReplaced ? Self(recognizer: ContactRecognizer(tapDuration: interval)) : self
                latest = observation
                let events = recognizer.receive(frame, at: observation.receivedAt, isResting: isResting, gesture: observation.gesture)
                return (isReplaced ? router : nil, events)
            }
        }

        mutating func settle(_ event: ContactRecognizer.Event, over observation: WindowController.ContactObservation?) {
            claim =
                switch (event.kind, event.phase) {
                case (.gesture(let gesture), .began): observation.map { observation in (gesture, observation) }
                case (.gesture, .ended), (.gesture, .cancelled): nil
                case (.gesture, _), (.tap, _), (.rest, _), (.force, _): claim
                }
        }
    }

    private struct Measurements: Sendable {
        var pointer: PointerMeasurement
        var presses: PressMeasurement
        var previous: MultitouchDevice.Frame?

        mutating func receive(_ update: WindowController.ContactObservation.Update, on surface: MultitouchDevice.Surface?) {
            switch update {
            case .cancelled:
                previous = nil
                pointer.interrupt()
            case .frame(let frame, _):
                pointer.receive(frame, after: previous, on: surface)
                presses.receive(frame)
                previous = frame
            }
        }
    }

    public let id: UUID
    public let senders: Set<UInt64>
    private let isTrackpad: Bool
    public let pad: MultitouchDevice?
    private let scroll: ScrollSession
    fileprivate let delivery = Mutex(Delivery())
    private let thresholds = Mutex<(first: TrackpadSettings.Click?, second: TrackpadSettings.Click?)>((nil, nil))
    private let updatesChannel = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    public var updates: AsyncStream<Void> { updatesChannel.stream }
    private let failuresChannel = AsyncStream<any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    public var failures: AsyncStream<any Error> { failuresChannel.stream }
    private let activityChannel = AsyncStream<CGPoint>.makeStream(bufferingPolicy: .bufferingNewest(1))
    public var activity: AsyncStream<CGPoint> { activityChannel.stream }
    private let reported: WheelEvent.Axes
    private let surface: MultitouchDevice.Surface?
    private let pointsPerLine: Double
    private let contacts: Mutex<Contacts>
    private let measurements: Mutex<Measurements>

    public init(
        id: UUID, senders: Set<UInt64>, isTrackpad: Bool, taggedWith tag: Int64, pad: MultitouchDevice?, reportingStepsAlong reported: WheelEvent.Axes, pointsPerLine: Double, capacity: Int
    ) throws(any Error) {
        (self.id, self.senders, self.isTrackpad, self.pad, self.reported, self.pointsPerLine) = (id, senders, isTrackpad, pad, reported, pointsPerLine)
        surface = try pad?.surface
        scroll = try ScrollSession(capacity: capacity, taggedWith: tag, pointsPerLine: pointsPerLine)
        contacts = Mutex(Contacts(recognizer: ContactRecognizer(tapDuration: .zero)))
        measurements = try Mutex(Measurements(pointer: PointerMeasurement(capacity: capacity), presses: PressMeasurement(capacity: capacity)))
    }

    // --- [PRESSES]

    func click(from sender: UInt64?, at timestamp: Duration) -> (fingers: Int, force: Double?)? {
        contacts.withLockIfAvailable { contacts in contacts.isFollowed(by: sender) ? contacts.recognizer.click().map { fingers in (fingers, contacts.recognizer.force(at: timestamp)) } : nil } ?? nil
    }

    fileprivate func press(_ stage: Int, from sender: UInt64?, at timestamp: Duration, _ route: (Trigger, PhysicalEvent.Edge) -> PhysicalEvent.Route) -> (notice: Notice?, isConsumed: Bool) {
        let change =
            contacts.withLockIfAvailable { contacts -> (ContactRecognizer.Event?, Double?, Pressure, Bool, Bool)? in
                switch contacts.latest {
                case let latest? where latest.matches(sender):
                    let held = contacts.recognizer.isPressing
                    let event = contacts.recognizer.press(to: stage)
                    return (event, contacts.recognizer.force(at: timestamp), contacts.pressure, held, contacts.recognizer.isPressing)
                case .some, nil: return nil
                }
            } ?? nil
        return change.map { event, force, pressure, held, active in
            let decision: PhysicalEvent.Route = event.map { input in route(input.trigger, PhysicalEvent.Edge(input.phase)) } ?? .pass
            let consumed = decision != .pass || held && pressure.consumed.load(ordering: .acquiring)
            pressure.consumed.store(active && consumed, ordering: .releasing)
            return (.press(stage: stage, force: force), consumed)
        } ?? (nil, false)
    }

    // --- [CONTACTS]

    func suppresses(_ sender: UInt64?, _ matches: (TouchRecognizer.Event) -> Bool) -> Bool {
        contacts.withLockIfAvailable { contacts in contacts.claim.map { claim in claim.observation.matches(sender) && matches(claim.gesture) } == true } ?? false
    }

    fileprivate func receive<Action>(_ observation: WindowController.ContactObservation, through router: InputRouter<Action>) {
        let (retiring, events) = contacts.withLock { contacts in contacts.receive(observation, through: router) }
        retiring?.cancel(device: id)
        events.forEach { event in
            let isPassed = router.route(event.input(from: observation, of: id)) == .pass
            contacts.withLock { contacts in contacts.settle(event, over: isPassed ? nil : observation) }
        }
        measurements.withLock { held in held.receive(observation.update, on: surface) }
        updatesChannel.continuation.yield(())
    }

    // --- [CONFIGURATION]

    public func apply(_ configuration: Configuration) {
        delivery.withLock { delivery in
            let diverted = delivery.diverted
            delivery = configuration.delivery
            delivery.diverted = diverted
        }
        contacts.withLock { contacts in contacts.recognizer.tapDuration = configuration.tapDuration }
        report { () throws(PointerError) in
            try scroll.configure(configuration.channels)
            try configuration.failure?.raise()
        }
    }

    @MainActor public func draw(on screen: Display.ID?) async {
        let frames = DispatchSource.makeUserDataReplaceSource(queue: .global(qos: .userInteractive))
        let stopped = Deferred<Void, Never>()
        frames.setEventHandler { @Sendable [self] in
            let deadline = Double(bitPattern: UInt64(frames.data))
            report { () throws(PointerError) in try scroll.advance(to: .seconds(deadline)) }
        }
        frames.setCancelHandler { @Sendable in stopped.resolve() }
        frames.activate()
        let link = screen?.screen.map { screen in DisplayLink(on: .screen(screen), paused: true) { _, target, _ in frames.replace(data: UInt((target / .seconds(1)).bitPattern)) } }
        let setPaused: (@Sendable (Bool) -> Void)? = link?.setPaused
        report { () throws(PointerError) in try scroll.attach(setPaused) }
        do { try await Task.waitForCancellation() } catch {
            link?.invalidate()
            frames.cancel()
            _ = await stopped.wait()
            report { () throws(PointerError) in try scroll.attach(nil) }
        }
    }

    private func report(_ body: () throws(PointerError) -> Void) { do throws(PointerError) { try body() } catch { failuresChannel.continuation.yield(error) } }

    public func setThresholds(_ settings: TrackpadSettings?) { thresholds.withLock { $0 = (settings?.click, settings?.secondClick) } }

    public func setDiverted(_ axes: WheelEvent.Axes) { delivery.withLock { delivery in delivery.diverted = axes } }

    // --- [WHEELS]

    public func receive(_ turn: WheelTurn, from origin: ScrollSession.Origin, trigger: ScrollAxis? = nil, route: (PhysicalEvent) -> PhysicalEvent.Route) {
        report { () throws(PointerError) in
            switch try scroll.receive(turn.count, along: turn.axis, at: turn.timestamp, elapsed: turn.elapsed) {
            case nil: return
            case _ where turn.isLast: try scroll.finish(along: turn.axis, at: turn.timestamp)
            case let movement?:
                measurements.withLock { held in held.pointer.receive(turn, steps: movement.steps) }
                let transform = delivery.withLock { $0.transform }
                let output = transform.output(for: turn.axis)
                let amount = movement.steps * output.gain
                let input = PhysicalEvent(
                    trigger: .wheel(trigger ?? output.axis.trigger), edge: .pulse, timestamp: turn.timestamp, device: id, modifiers: origin.flags ?? [], delta: output.axis.delta(amount),
                    location: origin.location)
                switch amount == 0 ? .consume : route(input) {
                case .pass: try scroll.scroll(movement.points, along: turn.axis, transformedBy: transform, at: turn.timestamp, from: origin)
                case .consume, .deferInput, .replay: try scroll.finish(along: turn.axis, at: turn.timestamp)
                }
            }
        }
        updatesChannel.continuation.yield(())
    }

    fileprivate func receive(_ notice: Notice, route: (PhysicalEvent) -> PhysicalEvent.Route) {
        let levels = thresholds.withLock { $0 }
        switch notice {
        case .motion(let distance, let conversion, let timestamp, let origin): report { () throws(PointerError) in try scroll.scroll(distance, using: conversion, at: timestamp, from: origin) }
        case .activity(let location):
            activityChannel.continuation.yield(location)
            return
        case .interrupted: report(scroll.cancel)
        case .click(let force): measurements.withLock { held in held.presses.click(force, at: levels.first) }
        case .press(let stage, let force): measurements.withLock { held in held.presses.press(force, at: levels.first, second: levels.second, stage: stage) }
        case .impulse(let wheel, let timing, let posted, let sampled):
            report { () throws(PointerError) in
                let axes = sampled.subtracting(reported)
                try measurements.withLock { held throws(PointerError) in try held.pointer.receive(wheel, at: timing, pointsPerLine: pointsPerLine, countingStepsAlong: axes) }
            }
            WheelEvent.Axis.allCases.lazy.filter { posted[$0.index] != 0 }.forEach { axis in
                receive(WheelTurn(axis: axis, count: posted[axis.index], timestamp: timing.timestamp), from: wheel.origin, route: route)
            }
        case .scroll(let wheel, let timing, let sample):
            report { () throws(PointerError) in
                let constant = delivery.withLock { $0.momentum ?? .zero }
                let counted = isTrackpad ? [] : WheelEvent.Axes(WheelEvent.Axis.allCases).subtracting(reported)
                try measurements.withLock { held throws(PointerError) in try held.pointer.receive(wheel, at: timing, pointsPerLine: pointsPerLine, countingStepsAlong: counted) }
                try scroll.follow(sample, timeConstant: constant, at: timing.timestamp, from: .init(location: wheel.location, flags: wheel.flags))
            }
        }
        updatesChannel.continuation.yield(())
    }

    public func receive(_ sample: MotionDecoder.Sample) {
        let (routed, sensor) = delivery.withLock { delivery in (delivery.diverted.union(delivery.posted), delivery.sensor) }
        report { () throws(PointerError) in
            try measurements.withLock { held throws(PointerError) in
                held.pointer.turn(routed.contains(.horizontal) ? 0 : Double(sample.wheel.x), along: .horizontal, at: sample.timestamp)
                held.pointer.turn(routed.contains(.vertical) ? 0 : Double(sample.wheel.y), along: .vertical, at: sample.timestamp)
                try held.pointer.move(sample.pointer, at: sample.timestamp, sensor: sensor)
            }
        }
        updatesChannel.continuation.yield(())
    }

    public func measured(at now: Duration) throws(PointerError) -> Measured {
        try measurements.withLock { held throws(PointerError) in Measured(pointer: try held.pointer.reading(at: now), presses: held.presses.reading) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WheelEvent.Axis {
    fileprivate var trigger: ScrollAxis {
        switch self {
        case .horizontal: .horizontal
        case .vertical: .vertical
        case .depth: .depth
        }
    }

    fileprivate func delta(_ distance: Double) -> SIMD2<Double> { self == .vertical ? SIMD2(0, distance) : SIMD2(distance, 0) }
}

extension ContactRecognizer.Event {
    fileprivate var trigger: Trigger {
        switch kind {
        case .tap: .gesture(.tap, fingers: fingerCount)
        case .rest: .gesture(.rest, fingers: fingerCount)
        case .force: .gesture(.force, fingers: fingerCount)
        case .gesture(let opening): .gesture(opening.direction.gesture, fingers: fingerCount)
        }
    }

    fileprivate func input(from observation: WindowController.ContactObservation, of device: UUID) -> PhysicalEvent {
        PhysicalEvent(
            trigger: trigger, edge: PhysicalEvent.Edge(phase), timestamp: observation.receivedAt, device: device, modifiers: CGEventFlags(observation.pointer?.modifiers ?? []), delta: displacement,
            location: observation.pointer?.location, instance: observation.senderID)
    }
}

extension TouchRecognizer.Direction {
    fileprivate var gesture: ContactGesture {
        switch self {
        case .left: .swipeLeft
        case .right: .swipeRight
        case .up: .swipeUp
        case .down: .swipeDown
        case .inward: .pinchIn
        case .outward: .pinchOut
        case .clockwise: .clockwise
        case .counterclockwise: .counterclockwise
        }
    }
}

extension PointingDevice.Configuration {
    public init(_ response: PointerResponse, delivery: PointingDevice.Delivery, channels requested: [WheelEvent.Axis: ResponseSettings], diverting available: WheelEvent.Axes = []) {
        let results = requested.map { axis, settings in (axis: axis, channel: Result { () throws(PointerError) in try response.channel(along: axis, settings) }) }
        let channels = Dictionary(uniqueKeysWithValues: results.compactMap { axis, channel in channel.success.map { (axis, $0) } })
        let active = WheelEvent.Axes(channels.keys)
        let diverted = active.intersection(available)
        let sensor = Result { () throws(PointerError) in try response.calibration }
        let fine = diverted.contains(WheelEvent.Axis.vertical) && requested[.vertical]?.usesFineSteps == true
        self.init(
            delivery: delivery, channels: channels, diversion: diverted.isEmpty ? nil : .init(axes: diverted, usesFineSteps: fine),
            failure: PointerError(results.map(\.channel.failure) + [sensor.failure]))
        self.delivery.posted = active.subtracting(diverted)
        self.delivery.sensor = sensor.success ?? nil
    }
}
