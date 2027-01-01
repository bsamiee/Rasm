internal import AppKit
internal import Atomics
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import HamvarKeyboardProtocol
internal import IdentifiedCollections
internal import InputMapping
internal import Keyboard
internal import Pointer
internal import Synchronization
internal import Tagged
internal import Trackpad
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated final class MotionInput: Sendable {
    final class Routes: AtomicReference, Sendable {
        let devices: [Device.ID: Unit]
        let units: [UInt64: Unit]
        let pads: [MultitouchDevice.ID: Unit]
        let screens: [Display]
        let timing: InputTiming
        let router: InputRouter
        let intercept: @Sendable (NormalizedInput) -> Bool
        let media: @Sendable (CGEvent) -> Bool
        let isVirtual: @Sendable (UInt64) -> Bool
        let keys: Bool
        let excluded: Set<UInt64>

        @MainActor init(devices: [Device.ID: Unit], screens: [Display], session: Session) {
            self.devices = devices
            let senders = devices.values.flatMap { device in device.senders.map { ($0, device) } }
            units = Dictionary(grouping: senders, by: \.0).compactMapValues { $0.count == 1 ? $0.first?.1 : nil }
            let attached = devices.values.compactMap { device in device.pad.map { ($0, device) } }
            pads = Dictionary(grouping: attached, by: \.0).compactMapValues { $0.count == 1 ? $0.first?.1 : nil }
            self.screens = screens
            router = session.input.router
            timing = session.store.preferences.input.timing
            intercept = session.actions.intercept
            media = session.indicators.intercept
            isVirtual = session.keyboard.isVirtual
            let keyboard = session.store.preferences.keyboard
            keys = keyboard.keysWithoutDevice
            excluded = Set(session.devices.all.lazy.filter { $0.kind == .keyboard && !keyboard[$0.id].enabled }.flatMap(\.serviceIDs))
        }
    }

    final class Unit: Sendable {
        let id: Device.ID
        let settings: PointerSettings
        let isTrackpad: Bool
        let contacts: Contacts
        let click: TrackpadSettings.Click?
        let senders: Set<UInt64>
        let pad: MultitouchDevice.ID?

        @MainActor init(_ device: MotionDevice, settings: PointerSettings) {
            id = device.device.id
            self.settings = settings
            isTrackpad = device.reading.isTrackpad
            contacts = device.contacts
            click = device.click
            senders = device.senders
            pad = device.pad?.id
        }
    }

    enum Notice: Sendable {
        case activity(CGPoint)
        case click(TrackpadSettings.Click, Double, Double?, CGPoint?)
        case scroll(WheelEvent.Quartz, WheelEvent.Timing, SIMD2<Double>?)
        case interrupted
    }

    private struct Cursor: Sendable {
        var captures: [UInt64?: WheelCapture<(axis: InputAxis, velocity: SIMD2<Double>?)>] = [:]
        var position: CGPoint?
        var device: Device.ID?
        var bounds: CGRect = .null
        var clicks: [InputSource: InputTrigger] = [:]
        var keys: Set<InputSource> = []
        var deferred: [InputSource: (timestamp: Duration, count: Int64?)] = [:]
    }

    let routes = ManagedAtomic<Routes?>(nil)
    let generation = Atomic<UInt64>(0)
    let notices = RingBuffer<(UInt64, Unit, Notice)>(capacity: Devices.Timing().capacity)
    let signals = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let observations = AsyncStream<(UInt64, Unit, WindowController.ContactObservation)>.makeStream(bufferingPolicy: .bufferingNewest(Devices.Timing().capacity))
    private let cursor = Mutex(Cursor())

    var filter: WindowController.InputFilter {
        let buttons = MouseButton.left.eventMask | MouseButton.right.eventMask | MouseButton.center.eventMask
        let events: NSEvent.EventTypeMask = [.mouseMoved, .keyDown, .keyUp, .flagsChanged, .systemDefined, .pressure, .mouseCancelled]
        let mask = buttons | WindowController.InputFilter.gestureMask | CGEventMask(events.rawValue)
        return .init(mask: mask, excludingSourceUserData: [Motion.tag], cancel: cancel, filter: receive)
    }

    // --- [LIFETIME]

    func retire(_ id: Device.ID) {
        let current = routes.load(ordering: .acquiring)
        let unit = current?.devices[id]
        unit?.contacts.live.store(false, ordering: .releasing)
        unit?.contacts.clear()
        reset(id, senders: unit?.senders ?? [])
        current?.router.cancel(device: id.rawValue)
    }

    func reset(_ id: Device.ID, senders: some Sequence<UInt64>) {
        cursor.withLock { cursor in
            cursor.clicks = cursor.clicks.filter { $0.key.device != id.rawValue }
            cursor.deferred = cursor.deferred.filter { $0.key.device != id.rawValue }
            cursor.keys = cursor.keys.filter { $0.device != id.rawValue }
            senders.forEach { cursor.captures[$0] = nil }
            switch cursor.device {
            case id:
                cursor.device = nil
                cursor.position = nil
            default: ()
            }
        }
    }

    func suspend() { interrupt(routes.exchange(nil, ordering: .acquiringAndReleasing)) }

    func cancel() { interrupt(routes.load(ordering: .acquiring)) }

    private func interrupt(_ current: Routes?) {
        generation.wrappingAdd(1, ordering: .acquiringAndReleasing)
        current?.devices.values.forEach { $0.contacts.clear() }
        cursor.withLock { $0 = Cursor() }
        current?.router.cancel()
        signals.continuation.yield(())
    }

    // --- [REPLAY]

    static func source() -> CGEventSource? {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        source?.userData = Motion.tag
        source?.pixelsPerLine = Motion.pointsPerLine
        return source
    }

    func replay(_ event: NormalizedInput, opening down: NormalizedInput) throws(PointerError) {
        let key = InputSource(down)
        let pending = cursor.withLock { cursor in cursor.deferred[key]?.timestamp == down.timestamp ? cursor.deferred.removeValue(forKey: key) : nil }
        switch pending {
        case let pending? where routes.load(ordering: .acquiring) != nil && down.edge == .down && (event.edge == .down || event.edge == .up):
            let source = try PointerError.require(Self.source(), or: .eventCreation)
            func make(_ edge: NormalizedInput) throws(PointerError) -> CGEvent {
                let replay: CGEvent?
                switch down.trigger {
                case .keyCode(let code): replay = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: edge.edge == .down)
                default:
                    let button: MouseButton =
                        switch down.trigger {
                        case .button(let value): value
                        default: .left
                        }
                    let type = edge.edge == .up ? button.eventTypes.up : button.eventTypes.down
                    let location = try PointerError.require(edge.location ?? down.location, or: .eventCreation)
                    replay = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location, mouseButton: button.cgMouseButton)
                    switch pending.count {
                    case let clicks?: replay?.setIntegerValueField(.mouseEventClickState, value: clicks)
                    case nil: ()
                    }
                }
                let output = try PointerError.require(replay, or: .eventCreation)
                output.flags = edge.modifiers
                return output
            }
            let start = try make(down)
            let end = try event.edge == .up ? make(event) : nil
            start.post(tap: .cgSessionEventTap)
            end?.post(tap: .cgSessionEventTap)
        default: ()
        }
    }

    private func decide(_ route: InputRouteDecision, for press: NormalizedInput, on event: CGEvent) -> CGEvent? {
        let key = InputSource(press)
        switch (route, press.edge) {
        case (.deferInput, .down):
            let count = event.type == .keyDown ? nil : event.getIntegerValueField(.mouseEventClickState)
            cursor.withLock { state in
                let repeated = event.type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                state.deferred[key] = repeated ? state.deferred[key] : (press.timestamp, count)
            }
        case (.consume, .up), (.pass, .up), (_, .cancel): cursor.withLock { $0.deferred[key] = nil }
        default: ()
        }
        return route == .pass ? event : nil
    }

    // --- [ROUTING]

    private func receive(_ type: CGEventType, _ event: CGEvent) -> CGEvent? {
        let epoch = generation.load(ordering: .acquiring)
        switch routes.load(ordering: .acquiring) {
        case nil: return event
        case let routes?:
            let result = notices.write { record -> (CGEvent?, Bool) in
                let dock = type == DockSwipe.eventType ? DockSwipe(event) : nil
                let sender = dock?.senderID ?? event.senderID
                let unit = sender.flatMap { routes.units[$0] }.flatMap { $0.contacts.live.load(ordering: .acquiring) ? $0 : nil }
                var notice: Notice?
                let output = route(type, event, through: routes, unit: unit, sender: sender, dock: dock, notice: &notice)
                record = unit.flatMap { unit in notice.map { (epoch, unit, $0) } }
                return (output, record != nil)
            }
            switch result {
            case (let output, true)?:
                signals.continuation.yield(())
                return output
            case (let output, false)?: return output
            case nil:
                interrupt(routes)
                return event
            }
        }
    }

    private func route(_ type: CGEventType, _ event: CGEvent, through routes: Routes, unit: Unit?, sender: UInt64?, dock: DockSwipe?, notice: inout Notice?) -> CGEvent? {
        let timestamp = event.uptime()
        func input(_ trigger: InputTrigger, _ edge: InputEdge, delta: SIMD2<Double> = .zero) -> NormalizedInput {
            NormalizedInput(trigger: trigger, edge: edge, timestamp: timestamp, device: unit?.id.rawValue, modifiers: event.flags, delta: delta, location: event.location, instance: sender)
        }
        switch type {
        case .keyDown, .keyUp:
            switch UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode)) {
            case let code? where sender.map(routes.isVirtual) != true:
                let key = input(.keyCode(code), type == .keyDown ? .down : .up)
                let source = InputSource(key)
                let recording = routes.router.isRecording(key)
                let paired = cursor.withLock { state in key.edge == .up ? state.keys.remove(source) != nil : state.keys.contains(source) }
                switch code {
                case Key.Special.escape.codes.key where !recording && !paired && routes.intercept(key): return nil
                case _ where recording || paired || (key.edge == .down && routes.keys && sender.map(routes.excluded.contains) != true):
                    switch key.edge {
                    case .down: _ = cursor.withLock { $0.keys.insert(source) }
                    default: ()
                    }
                    return decide(routes.router.route(key), for: key, on: event)
                default: return event
                }
            default: return event
            }
        case .flagsChanged: return routes.media(event) ? nil : event
        case _ where type == MediaKey.eventType: return routes.media(event) ? nil : event
        case .scrollWheel: return scroll(event, through: routes, unit: unit, at: timestamp, notice: &notice)
        case _ where type.rawValue == NSEvent.EventType.pressure.rawValue:
            switch (unit, NSEvent(cgEvent: event)) {
            case (let unit?, let pressure?) where unit.isTrackpad && pressure.type == .pressure:
                let sample = input(.gesture(.force, fingers: 0), .change)
                return unit.contacts.pressure(pressure.stage, event: sample, on: unit, through: routes.router, notice: &notice) ? nil : event
            default: return event
            }
        case _ where type.rawValue == NSEvent.EventType.mouseCancelled.rawValue:
            interrupt(routes)
            return event
        default:
            switch (type, MouseButton.Change(event)) {
            case (.mouseMoved, _), (_, .button(_, .dragged)):
                let delta = SIMD2(event.getDoubleValueField(.mouseEventDeltaX), event.getDoubleValueField(.mouseEventDeltaY))
                let sample = input(.movement, .change, delta: delta)
                let route = routes.router.route(sample, intercept: routes.intercept)
                return move(event, by: delta, on: unit, route: route, screens: routes.screens, notice: &notice)
            case (_, .button(let button, let phase)):
                let press = input(.button(button), phase == .down ? .down : .up)
                notice = .activity(event.location)
                switch (button, unit) {
                case (.left, let unit?) where unit.isTrackpad:
                    let key = InputSource(press)
                    let trigger: InputTrigger?
                    switch press.edge {
                    case .down:
                        trigger = unit.contacts.click(press, on: unit, notice: &notice).map { .gesture(.click, fingers: $0) }
                        cursor.withLock { $0.clicks[key] = trigger }
                    default: trigger = cursor.withLock { $0.clicks.removeValue(forKey: key) }
                    }
                    switch trigger {
                    case let trigger?:
                        let gesture = input(trigger, press.edge)
                        switch routes.intercept(gesture) || routes.intercept(press) ? InputRouteDecision.consume : routes.router.route(gesture) {
                        case .pass: return decide(routes.router.route(press), for: press, on: event)
                        case let decision: return decide(decision, for: gesture, on: event)
                        }
                    case nil: ()
                    }
                default: ()
                }
                return decide(routes.router.route(press, intercept: routes.intercept), for: press, on: event)
            default: return unit?.contacts.suppresses(sender, motion: dock?.motion) == true ? nil : event
            }
        }
    }

    private func move(_ event: CGEvent, by delta: SIMD2<Double>, on unit: Unit?, route: InputRouteDecision, screens: [Display], notice: inout Notice?) -> CGEvent? {
        cursor.withLock { cursor in
            let changed = unit?.id != cursor.device
            let origin = changed ? nil : cursor.position
            cursor.device = unit?.id
            let location = event.location
            let start = origin ?? CGPoint(x: location.x - delta.x, y: location.y - delta.y)
            switch (route, unit?.settings.axes) {
            case (.pass, let axes?):
                let vector = (axes.swap ? SIMD2(delta.y, delta.x) : delta) * axes.scale
                cursor.position = event.rewritePointer(from: start, by: CGVector(dx: vector.x, dy: vector.y))
            case (.pass, nil): cursor.position = location
            default: cursor.position = start
            }
            switch unit {
            case .some where changed || !cursor.bounds.contains(event.location):
                cursor.bounds = screens.display(at: event.location)?.bounds ?? .infinite
                notice = .activity(event.location)
            default: ()
            }
        }
        return route == .pass ? event : nil
    }

    // --- [WHEELS]

    private func scroll(_ event: CGEvent, through routes: Routes, unit: Unit?, at time: Duration, notice: inout Notice?) -> CGEvent? {
        let pad = unit?.isTrackpad == true
        let horizontal = pad ? unit?.settings.padDirection : unit?.settings.thumbDirection
        let vertical = pad ? unit?.settings.padDirection : unit?.settings.wheelDirection
        let ownX = unit?.contacts.thumb.load(ordering: .acquiring) == true
        let ownY = unit?.contacts.wheel.load(ordering: .acquiring) == true
        event.rewriteScroll(horizontal: ownX ? .suppress : horizontal?.rewrite ?? .unchanged, vertical: ownY ? .suppress : vertical?.rewrite ?? .unchanged)
        let wheel: WheelEvent.Quartz
        let timing: WheelEvent.Timing
        switch WheelEvent.Quartz(event) {
        case let sample?:
            wheel = sample
            switch sample.timing(readAt: time) {
            case let clock?: timing = clock
            case nil: return event
            }
        case nil: return event
        }
        let sender = wheel.senderID
        let delta = wheel.displacement(pointsPerLine: Motion.pointsPerLine)
        switch timing.stage {
        case .ignored, .preview: return event
        case .impulse where delta == .zero:
            let depth = wheel.pointDelta.z != 0 || wheel.lineDelta.z != 0 || wheel.fixedPointDelta.z != 0
            return !depth && (ownX || ownY) ? nil : event
        case _ where unit?.contacts.suppresses(sender, wheel: true) == true:
            cursor.withLock { $0.captures[sender] = nil }
            notice = .interrupted
            return nil
        default: break
        }
        let glide = pad && unit?.contacts.glide.load(ordering: .acquiring) == true ? unit?.settings.glide : nil
        let selection = cursor.withLock { state -> (axis: InputAxis?, edge: InputEdge, velocity: SIMD2<Double>?) in
            let prior = state.captures[sender]
            let route = timing.route(prior) { _ -> (axis: InputAxis, velocity: SIMD2<Double>?)? in
                let axis: InputAxis = abs(delta.x) > abs(delta.y) ? .horizontal : .vertical
                return delta == .zero ? nil : (axis, glide == nil ? nil : .zero)
            }
            let velocity: SIMD2<Double>? =
                switch (timing.stage, prior) {
                case (.gesture(.changed), let held?) where held.phase == .gesture, (.gesture(.ended), let held?) where held.phase == .gesture:
                    held.owner.velocity.map { last in
                        let gap = timing.timestamp - held.timestamp
                        return timing.timestamp > held.handoffDeadline() ? .zero : delta == .zero || gap <= .zero ? last : delta / (gap / .seconds(1))
                    }
                case (.momentum, let held?) where held.phase == .gesture: nil
                default: route.owner?.velocity
                }
            let axis = route.owner?.axis
            let edge: InputEdge =
                switch timing.stage {
                case .gesture(.ended), .momentum(.ended): .up
                case .gesture(.cancelled), .momentum(.cancelled): .cancel
                case .gesture: route.startsSequence ? .down : .change
                case .momentum: prior?.phase == .handoff ? .down : .change
                default: .pulse
                }
            let release = timing.stage == .gesture(.ended)
            let speed = axis == nil || glide == nil || release && velocity == .zero && glide != .zero ? nil : velocity
            switch (timing.stage, axis) {
            case (.impulse, _), (_, nil): state.captures[sender] = route.capture
            default: state.captures[sender] = route.capture?.map { ($0.axis, speed) }
            }
            return (axis, edge, release || timing.isMomentum ? speed : nil)
        }
        switch selection.axis {
        case .some where timing.isMomentum && selection.velocity != nil: return nil
        case let axis?:
            let sample = NormalizedInput(
                trigger: .wheel(axis), edge: selection.edge, timestamp: timing.timestamp, device: unit?.id.rawValue, modifiers: wheel.flags, delta: delta, location: wheel.location, instance: sender)
            switch routes.router.route(sample, intercept: routes.intercept) {
            case .pass: break
            case .consume, .deferInput, .replay:
                cursor.withLock { state in state.captures[sender] = state.captures[sender]?.map { (axis: $0.axis, velocity: nil) } }
                notice = .interrupted
                return nil
            }
        case nil: break
        }
        notice = .scroll(wheel, timing, selection.velocity)
        return event
    }
}
